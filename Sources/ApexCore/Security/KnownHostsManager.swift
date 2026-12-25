import Foundation
import CryptoKit

/// Marker prefix in OpenSSH `known_hosts` lines.
public enum KnownHostMarker: String, Codable, Sendable, Equatable {
    case standard = "standard"
    case certAuthority = "@cert-authority"
    case revoked = "@revoked"
}

/// Represents a parsed public key trust entry from `~/.ssh/known_hosts`.
public struct KnownHostEntry: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public let lineNumber: Int
    public let rawLine: String
    public let marker: KnownHostMarker
    public let hostPattern: String
    public let keyType: String
    public let base64PublicKey: String
    public let comment: String?
    public let fingerprintSHA256: String

    public init(
        id: UUID = UUID(),
        lineNumber: Int,
        rawLine: String,
        marker: KnownHostMarker = .standard,
        hostPattern: String,
        keyType: String,
        base64PublicKey: String,
        comment: String? = nil,
        fingerprintSHA256: String? = nil
    ) {
        self.id = id
        self.lineNumber = lineNumber
        self.rawLine = rawLine
        self.marker = marker
        self.hostPattern = hostPattern
        self.keyType = keyType
        self.base64PublicKey = base64PublicKey
        self.comment = comment
        self.fingerprintSHA256 = fingerprintSHA256 ?? KnownHostsManager.computeSHA256Fingerprint(base64PublicKey: base64PublicKey)
    }

    /// Whether this entry uses HMAC-SHA1 hashed hostname format (`|1|salt|hash`).
    public var isHashed: Bool {
        hostPattern.hasPrefix("|1|")
    }

    /// Individual host tokens split by comma (for unhashed entries).
    public var individualHosts: [String] {
        if isHashed {
            return [hostPattern]
        }
        return hostPattern
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    public var displayHostTitle: String {
        if isHashed {
            return "哈希混淆主机 (Hashed Host)"
        }
        return individualHosts.joined(separator: ", ")
    }

    public var algorithmBadge: String {
        let lower = keyType.lowercased()
        if lower.contains("ed25519") {
            return "ED25519"
        } else if lower.contains("ecdsa") {
            return "ECDSA"
        } else if lower.contains("rsa") {
            return "RSA"
        } else if lower.contains("dss") || lower.contains("dsa") {
            return "DSA"
        }
        return keyType.uppercased()
    }

    /// Checks whether this entry matches a target host and port according to OpenSSH `known_hosts` conventions.
    public func matchesEndpoint(host: String, port: Int = 22) -> Bool {
        var cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if cleanHost.hasPrefix("[") && cleanHost.hasSuffix("]") && cleanHost.count > 2 {
            cleanHost = String(cleanHost.dropFirst().dropLast())
        }
        guard !cleanHost.isEmpty, !isHashed else { return false }

        let bracketed = "[\(cleanHost)]:\(port)"
        for token in individualHosts {
            let lowerToken = token.lowercased()
            if port == 22 {
                if lowerToken == cleanHost || lowerToken == bracketed {
                    return true
                }
            } else {
                if lowerToken == bracketed {
                    return true
                }
            }
        }
        return false
    }
}

/// Represents a host key conflict where the same endpoint and key algorithm have multiple differing fingerprints.
public struct KnownHostConflict: Identifiable, Sendable, Equatable {
    public var id: String { "\(endpoint)|\(keyType)" }
    public let endpoint: String
    public let keyType: String
    public let conflictingEntries: [KnownHostEntry]

    public init(endpoint: String, keyType: String, conflictingEntries: [KnownHostEntry]) {
        self.endpoint = endpoint
        self.keyType = keyType
        self.conflictingEntries = conflictingEntries
    }
}

/// Manages parsing, SHA-256 fingerprint calculation, conflict detection, and atomic editing of `~/.ssh/known_hosts`.
public final class KnownHostsManager: ObservableObject, @unchecked Sendable {
    public static let shared = KnownHostsManager()

    @Published public private(set) var entries: [KnownHostEntry] = []
    @Published public private(set) var conflicts: [KnownHostConflict] = []

    public let fileURL: URL
    private let lock = NSLock()
    private var lockedEntries: [KnownHostEntry] = []
    private var lockedConflicts: [KnownHostConflict] = []
    private var publishGeneration: UInt64 = 0

    /// Thread-safe snapshot of parsed entries.
    public func currentEntries() -> [KnownHostEntry] {
        lock.lock()
        defer { lock.unlock() }
        return lockedEntries
    }

    /// Thread-safe snapshot of detected host-key conflicts.
    public func currentConflicts() -> [KnownHostConflict] {
        lock.lock()
        defer { lock.unlock() }
        return lockedConflicts
    }

    private func stageStateLocked(
        entries newEntries: [KnownHostEntry],
        conflicts newConflicts: [KnownHostConflict]
    ) -> UInt64 {
        lockedEntries = newEntries
        lockedConflicts = newConflicts
        publishGeneration &+= 1
        return publishGeneration
    }

    /// Publishes `@Published` properties strictly AFTER `self.lock` has been released,
    /// using a monotonic generation guard to prevent stale overwrites and re-entrant `NSLock` deadlocks.
    private func publishStateUnlocked(
        entries newEntries: [KnownHostEntry],
        conflicts newConflicts: [KnownHostConflict],
        generation: UInt64
    ) {
        let apply: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let currentGen = self.publishGeneration
            let latestEntries = self.lockedEntries
            let latestConflicts = self.lockedConflicts
            self.lock.unlock()
            if currentGen == generation {
                self.entries = newEntries
                self.conflicts = newConflicts
            } else {
                self.entries = latestEntries
                self.conflicts = latestConflicts
            }
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    public static func defaultFileURL(
        for channel: DistributionChannel = .current,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        appSupportDirectory: URL? = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    ) -> URL {
        switch channel {
        case .appStore:
            let appSupport = appSupportDirectory ?? homeDirectory.appendingPathComponent("Library/Application Support", isDirectory: true)
            return appSupport.appendingPathComponent("ApexTerm/SSH/known_hosts")
        case .direct:
            return homeDirectory.appendingPathComponent(".ssh/known_hosts")
        }
    }

    public var displayPath: String {
        let path = fileURL.path
        if path == Self.defaultFileURL(for: .direct).path {
            return "~/.ssh/known_hosts"
        }
        if path.hasSuffix("/ApexTerm/SSH/known_hosts") {
            return "Application Support/ApexTerm/SSH/known_hosts"
        }
        return SessionBundleExporter.portablePath(path)
    }

    public init(fileURL: URL? = nil, distributionChannel: DistributionChannel = .current) {
        if let custom = fileURL {
            self.fileURL = custom
        } else {
            self.fileURL = Self.defaultFileURL(for: distributionChannel)
        }
        reload()
    }

    /// Computes the standard OpenSSH `SHA256:<unpadded-base64>` fingerprint from a base64-encoded public key blob.
    public static func computeSHA256Fingerprint(base64PublicKey: String) -> String {
        let trimmed = base64PublicKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let keyData = Data(base64Encoded: trimmed) ?? Data(trimmed.utf8)
        let digest = SHA256.hash(data: keyData)
        let b64 = Data(digest).base64EncodedString().replacingOccurrences(of: "=", with: "")
        return "SHA256:\(b64)"
    }

    /// Parses the text content of an OpenSSH `known_hosts` file.
    public static func parse(content: String) -> [KnownHostEntry] {
        var result: [KnownHostEntry] = []
        let lines = content.components(separatedBy: .newlines)

        for (index, rawLine) in lines.enumerated() {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }

            let tokens = tokenizeWhitespace(trimmed)
            guard tokens.count >= 3 else { continue }

            var cursor = 0
            var marker: KnownHostMarker = .standard
            if tokens[0] == "@cert-authority" {
                marker = .certAuthority
                cursor = 1
            } else if tokens[0] == "@revoked" {
                marker = .revoked
                cursor = 1
            }

            guard tokens.count >= cursor + 3 else { continue }
            let hostPattern = tokens[cursor]
            let keyType = tokens[cursor + 1]
            let base64Key = tokens[cursor + 2]
            guard !hostPattern.isEmpty, !keyType.isEmpty, !base64Key.isEmpty else { continue }

            let comment: String?
            if tokens.count > cursor + 3 {
                let joined = tokens[(cursor + 3)...].joined(separator: " ").trimmingCharacters(in: .whitespaces)
                comment = joined.isEmpty ? nil : joined
            } else {
                comment = nil
            }

            let entry = KnownHostEntry(
                lineNumber: index + 1,
                rawLine: rawLine,
                marker: marker,
                hostPattern: hostPattern,
                keyType: keyType,
                base64PublicKey: base64Key,
                comment: comment
            )
            result.append(entry)
        }
        return result
    }

    /// Detects host endpoints that have multiple conflicting fingerprints for the same key algorithm.
    public static func detectConflicts(in entries: [KnownHostEntry]) -> [KnownHostConflict] {
        var grouped: [String: [KnownHostEntry]] = [:]
        var keyMeta: [String: (endpoint: String, keyType: String)] = [:]

        for entry in entries where !entry.isHashed && entry.marker == .standard {
            for hostToken in entry.individualHosts {
                let normalizedHost = normalizeEndpointToken(hostToken)
                let groupKey = "\(normalizedHost)|\(entry.keyType.lowercased())"
                grouped[groupKey, default: []].append(entry)
                if keyMeta[groupKey] == nil {
                    keyMeta[groupKey] = (normalizedHost, entry.keyType)
                }
            }
        }

        var conflicts: [KnownHostConflict] = []
        for (groupKey, groupEntries) in grouped {
            let distinctFingerprints = Set(groupEntries.map(\.fingerprintSHA256))
            if distinctFingerprints.count > 1, let meta = keyMeta[groupKey] {
                conflicts.append(
                    KnownHostConflict(
                        endpoint: meta.endpoint,
                        keyType: meta.keyType,
                        conflictingEntries: groupEntries
                    )
                )
            }
        }

        return conflicts.sorted { lhs, rhs in
            if lhs.endpoint != rhs.endpoint { return lhs.endpoint < rhs.endpoint }
            return lhs.keyType < rhs.keyType
        }
    }

    private static func normalizeEndpointToken(_ token: String) -> String {
        let lower = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix("["), lower.hasSuffix("]:22") {
            let inner = String(lower.dropFirst().dropLast(4))
            if !inner.contains(":") {
                return inner
            }
        }
        return lower
    }

    /// Filters entries by host pattern, key algorithm, SHA-256 fingerprint, comment, or marker.
    public static func filter(_ entries: [KnownHostEntry], query: String) -> [KnownHostEntry] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return entries }
        return entries.filter { item in
            item.hostPattern.lowercased().contains(q)
                || item.displayHostTitle.lowercased().contains(q)
                || item.keyType.lowercased().contains(q)
                || item.algorithmBadge.lowercased().contains(q)
                || item.fingerprintSHA256.lowercased().contains(q)
                || (item.comment?.lowercased().contains(q) ?? false)
                || item.marker.rawValue.lowercased().contains(q)
        }
    }

    /// Reloads `~/.ssh/known_hosts` from disk and updates `entries` and `conflicts`.
    public func reload() {
        let stateToPublish: (entries: [KnownHostEntry], conflicts: [KnownHostConflict], generation: UInt64)
        lock.lock()
        if FileManager.default.fileExists(atPath: fileURL.path) {
            do {
                let content = try String(contentsOf: fileURL, encoding: .utf8)
                let parsed = Self.parse(content: content)
                let detected = Self.detectConflicts(in: parsed)
                let gen = stageStateLocked(entries: parsed, conflicts: detected)
                stateToPublish = (parsed, detected, gen)
            } catch {
                ApexLog.ssh.warning("Failed to read known_hosts: \(ApexLog.sanitize(error.localizedDescription), privacy: .public)")
                let gen = stageStateLocked(entries: [], conflicts: [])
                stateToPublish = ([], [], gen)
            }
        } else {
            let gen = stageStateLocked(entries: [], conflicts: [])
            stateToPublish = ([], [], gen)
        }
        lock.unlock()

        publishStateUnlocked(
            entries: stateToPublish.entries,
            conflicts: stateToPublish.conflicts,
            generation: stateToPublish.generation
        )
    }

    /// Backup file URL (`known_hosts.bak` in the same directory).
    public var backupFileURL: URL {
        fileURL.appendingPathExtension("bak")
    }

    /// Removes a specific `KnownHostEntry` by ID, writing an atomic `.bak` backup before saving.
    @discardableResult
    public func removeEntry(id: UUID) throws -> Bool {
        var stateToPublish: (entries: [KnownHostEntry], conflicts: [KnownHostConflict], generation: UInt64)?
        do {
            lock.lock()
            defer { lock.unlock() }

            guard FileManager.default.fileExists(atPath: fileURL.path) else { return false }
            let content = try String(contentsOf: fileURL, encoding: .utf8)
            let currentEntries = Self.parse(content: content)
            guard let target = lockedEntries.first(where: { $0.id == id }) ?? currentEntries.first(where: { $0.id == id }) else {
                return false
            }

            var lines = content.components(separatedBy: "\n")
            let targetIndex = target.lineNumber - 1
            if targetIndex >= 0 && targetIndex < lines.count && lines[targetIndex].trimmingCharacters(in: .whitespacesAndNewlines) == target.rawLine.trimmingCharacters(in: .whitespacesAndNewlines) {
                lines.remove(at: targetIndex)
            } else if let fallbackIdx = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines) == target.rawLine.trimmingCharacters(in: .whitespacesAndNewlines) }) {
                lines.remove(at: fallbackIdx)
            } else {
                return false
            }

            stateToPublish = try writeUpdatedLinesLocked(lines, originalContent: content)
        } catch {
            ApexLog.ssh.error("Failed to remove known_hosts entry: \(ApexLog.sanitize(error.localizedDescription), privacy: .public)")
            throw error
        }

        if let stateToPublish {
            publishStateUnlocked(
                entries: stateToPublish.entries,
                conflicts: stateToPublish.conflicts,
                generation: stateToPublish.generation
            )
        }
        return true
    }

    /// Removes all entries matching `(host, port)`. If a line contains multiple comma-separated hosts,
    /// only the matching host token is removed from that line while preserving sibling hosts.
    @discardableResult
    public func removeEntries(matchingEndpoint host: String, port: Int = 22) throws -> Int {
        var stateToPublish: (entries: [KnownHostEntry], conflicts: [KnownHostConflict], generation: UInt64)?
        var modifiedCount = 0

        do {
            lock.lock()
            defer { lock.unlock() }

            guard FileManager.default.fileExists(atPath: fileURL.path) else { return 0 }
            let content = try String(contentsOf: fileURL, encoding: .utf8)
            let lines = content.components(separatedBy: "\n")
            var cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if cleanHost.hasPrefix("[") && cleanHost.hasSuffix("]") && cleanHost.count > 2 {
                cleanHost = String(cleanHost.dropFirst().dropLast())
            }
            guard !cleanHost.isEmpty else { return 0 }
            let bracketed = "[\(cleanHost)]:\(port)"

            var updatedLines: [String] = []

            for rawLine in lines {
                let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else {
                    updatedLines.append(rawLine)
                    continue
                }

                let tokens = Self.tokenizeWhitespace(trimmed)
                if tokens.first == "@cert-authority" || tokens.first == "@revoked" {
                    // Preserve trust authority and revoked-key security markers.
                    updatedLines.append(rawLine)
                    continue
                }
                guard tokens.count >= 3 else {
                    updatedLines.append(rawLine)
                    continue
                }

                let hostPattern = tokens[0]
                if hostPattern.hasPrefix("|1|") {
                    if Self.matchesHashedHostPattern(hostPattern, cleanHost: cleanHost, port: port) {
                        modifiedCount += 1
                    } else {
                        updatedLines.append(rawLine)
                    }
                    continue
                }

                let individual = hostPattern.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                let remaining = individual.filter { token in
                    let lower = token.lowercased()
                    if port == 22 {
                        return lower != cleanHost && lower != bracketed
                    } else {
                        return lower != bracketed
                    }
                }

                if remaining.count == individual.count {
                    updatedLines.append(rawLine)
                } else {
                    modifiedCount += 1
                    if !remaining.isEmpty {
                        var rebuiltTokens = tokens
                        rebuiltTokens[0] = remaining.joined(separator: ",")
                        updatedLines.append(rebuiltTokens.joined(separator: " "))
                    }
                }
            }

            if modifiedCount > 0 {
                stateToPublish = try writeUpdatedLinesLocked(updatedLines, originalContent: content)
            }
        } catch {
            ApexLog.ssh.error("Failed to remove known_hosts entries for endpoint: \(ApexLog.sanitize(error.localizedDescription), privacy: .public)")
            throw error
        }

        if let stateToPublish {
            publishStateUnlocked(
                entries: stateToPublish.entries,
                conflicts: stateToPublish.conflicts,
                generation: stateToPublish.generation
            )
        }
        return modifiedCount
    }

    private func writeUpdatedLinesLocked(
        _ lines: [String],
        originalContent: String
    ) throws -> (entries: [KnownHostEntry], conflicts: [KnownHostConflict], generation: UInt64) {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try originalContent.write(to: backupFileURL, atomically: true, encoding: .utf8)
        let newContent = lines.joined(separator: "\n")
        try newContent.write(to: fileURL, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        let parsed = Self.parse(content: newContent)
        let detected = Self.detectConflicts(in: parsed)
        let generation = stageStateLocked(entries: parsed, conflicts: detected)
        return (parsed, detected, generation)
    }

    /// Matches OpenSSH `HashKnownHosts` entries formatted as `|1|<base64_salt>|<base64_hmac_sha1>`.
    public static func matchesHashedHostPattern(_ pattern: String, cleanHost: String, port: Int) -> Bool {
        let parts = pattern.split(separator: "|", omittingEmptySubsequences: false)
        // "|1|salt|hash" -> ["", "1", salt, hash]
        guard parts.count == 4, parts[0].isEmpty, parts[1] == "1",
              let salt = Data(base64Encoded: String(parts[2])),
              let expectedHash = Data(base64Encoded: String(parts[3])),
              !salt.isEmpty, !expectedHash.isEmpty else {
            return false
        }
        let candidates: [String] = port == 22 ? [cleanHost, "[\(cleanHost)]:22"] : ["[\(cleanHost)]:\(port)"]
        let key = SymmetricKey(data: salt)
        for candidate in candidates {
            let mac = HMAC<Insecure.SHA1>.authenticationCode(for: Data(candidate.utf8), using: key)
            if Data(mac) == expectedHash {
                return true
            }
        }
        return false
    }

    private static func tokenizeWhitespace(_ text: String) -> [String] {
        text.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
    }
}
