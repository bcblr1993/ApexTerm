import Foundation
import CryptoKit
import Darwin
import os
import ApexCore

/// Thread-safe, reference-counted pool of shared OpenSSH ControlMaster sockets.
///
/// Connections sharing the same `(user, host, port, jumpChainHash, keyFingerprint, proxyCommandHash)`
/// reuse a single authenticated ControlMaster socket, eliminating duplicate 2FA/TOTP prompts
/// and handshakes across PTY tabs, SFTP transfers, agentless probes, and connected batch hosts.
public final class SSHControlMasterPool: @unchecked Sendable {
    public static let shared = SSHControlMasterPool()

    private static let poolEnabledLock = OSAllocatedUnfairLock(initialState: true)

    /// Global toggle controlling whether `NativeSSHSession` acquires shared mux sockets from the pool.
    public static var isPoolEnabled: Bool {
        get { poolEnabledLock.withLock { $0 } }
        set { poolEnabledLock.withLock { $0 = newValue } }
    }

    /// Deterministic connection identity key governing ControlMaster socket sharing.
    public struct ConnectionKey: Hashable, Sendable, Equatable {
        public let user: String
        public let host: String
        public let port: Int
        public let jumpChainHash: String
        public let keyFingerprint: String
        public let proxyCommandHash: String

        public init(
            user: String,
            host: String,
            port: Int,
            jumpChainHash: String,
            keyFingerprint: String,
            proxyCommandHash: String
        ) {
            self.user = user
            self.host = host
            self.port = port
            self.jumpChainHash = jumpChainHash
            self.keyFingerprint = keyFingerprint
            self.proxyCommandHash = proxyCommandHash
        }

        /// Lowercase SHA-256 hex digest of all connection dimensions.
        public var digestHex: String {
            let canonical = [
                user,
                host,
                String(port),
                jumpChainHash,
                keyFingerprint,
                proxyCommandHash
            ].joined(separator: "\u{0000}")
            let digest = SHA256.hash(data: Data(canonical.utf8))
            return digest.map { String(format: "%02x", $0) }.joined()
        }

        /// Short 8-hex identifier (`s-<8hex>`) used for direct-distribution `/tmp` sockets.
        public var directSocketIdentifier: String {
            "s-\(String(digestHex.prefix(8)))"
        }

        /// Short 6-hex suffix used by `SandboxSSHPaths` to form `apx-<6hex>` under App Store containers.
        public var sandboxHexIdentifier: String {
            String(digestHex.prefix(6))
        }
    }

    /// Active lease token returned by `acquireSocket(...)`. Releasing all leases tears down the master.
    public struct Lease: Sendable, Equatable {
        public let id: UUID
        public let key: ConnectionKey
        public let shortID: String
        public let socketPath: String
        public let controlSocketOption: String
        public let canUseControlSocket: Bool

        public init(
            id: UUID = UUID(),
            key: ConnectionKey,
            shortID: String,
            socketPath: String,
            controlSocketOption: String,
            canUseControlSocket: Bool
        ) {
            self.id = id
            self.key = key
            self.shortID = shortID
            self.socketPath = socketPath
            self.controlSocketOption = controlSocketOption
            self.canUseControlSocket = canUseControlSocket
        }
    }

    typealias SocketTeardownHandler = @Sendable (
        _ socketPath: String,
        _ controlOption: String,
        _ destination: String,
        _ port: Int,
        _ distributionChannel: DistributionChannel,
        _ bridgeExecutableURL: URL,
        _ sandboxPaths: SandboxSSHPaths
    ) -> Void

    private struct PoolEntry {
        var leaseIDs: Set<UUID>
        let shortID: String
        let socketPath: String
        let controlSocketOption: String
        let canUseControlSocket: Bool
        let destination: String
        let port: Int
        let distributionChannel: DistributionChannel
        let bridgeExecutableURL: URL
        let sandboxPaths: SandboxSSHPaths
    }

    private let lock = NSLock()
    private var entries: [ConnectionKey: PoolEntry] = [:]
    private var creationGates: [ConnectionKey: ControlSocketGate] = [:]
    private let directSocketDirectory: URL
    private let teardownHandler: SocketTeardownHandler
    private let usesCustomTeardownHandler: Bool

    /// Creates and validates a private `0700` per-user socket directory under `/tmp` (short path < 30 bytes
    /// to preserve Darwin's 104-byte `sun_path` budget while eliminating `/tmp` world-writable pre-creation DoS).
    public static func defaultPrivateDirectSocketDirectory() -> URL {
        let dirPath = "/tmp/apx-\(getuid())"
        var st = stat()
        if lstat(dirPath, &st) == 0 {
            if (st.st_mode & S_IFMT) == S_IFDIR && st.st_uid == getuid() {
                if (st.st_mode & 0o077) != 0 {
                    _ = chmod(dirPath, 0o700)
                }
                return URL(fileURLWithPath: dirPath, isDirectory: true)
            }
            // Path exists but is a symlink or owned by another user — fall back to per-user TMPDIR.
            let fallback = FileManager.default.temporaryDirectory.appendingPathComponent("apx-mux", isDirectory: true)
            try? SecurityHardeningHelpers.ensurePrivateDirectory(at: fallback)
            return fallback
        }
        if mkdir(dirPath, 0o700) == 0 {
            _ = chmod(dirPath, 0o700)
            return URL(fileURLWithPath: dirPath, isDirectory: true)
        }
        let fallback = FileManager.default.temporaryDirectory.appendingPathComponent("apx-mux", isDirectory: true)
        try? SecurityHardeningHelpers.ensurePrivateDirectory(at: fallback)
        return fallback
    }

    public convenience init(directSocketDirectory: URL? = nil) {
        self.init(directSocketDirectory: directSocketDirectory, teardownHandler: nil)
    }

    init(
        directSocketDirectory: URL? = nil,
        teardownHandler: SocketTeardownHandler? = nil
    ) {
        self.directSocketDirectory = directSocketDirectory ?? Self.defaultPrivateDirectSocketDirectory()
        self.usesCustomTeardownHandler = teardownHandler != nil
        self.teardownHandler = teardownHandler ?? Self.defaultPerformControlSocketExit
    }

    // MARK: - Key Construction

    public static func makeKey(for session: Session, resolvedJumpHops: [Session] = []) -> ConnectionKey {
        let normalizedUser = session.username.trimmingCharacters(in: .whitespacesAndNewlines)
        var normalizedHost = session.host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalizedHost.hasPrefix("[") && normalizedHost.hasSuffix("]") && normalizedHost.count >= 2 {
            normalizedHost = String(normalizedHost.dropFirst().dropLast())
        }

        let jumpSpec: String
        if resolvedJumpHops.isEmpty {
            let chainIds = session.effectiveJumpServerChain
            jumpSpec = chainIds.isEmpty ? "none" : chainIds.map(\.uuidString).joined(separator: ",")
        } else {
            jumpSpec = resolvedJumpHops
                .map { "\($0.username)@\($0.host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()):\($0.port)" }
                .joined(separator: ",")
        }
        let jumpChainHash = shortSHA256(jumpSpec)

        let keyFingerprintInput: String
        switch session.authMethod {
        case .privateKey(let keyRef, _):
            keyFingerprintInput = "key:\(normalizeAuthPath(keyRef))"
        case .certificate(let keyRef, let certPath, _):
            keyFingerprintInput = "cert:\(normalizeAuthPath(keyRef))|\(normalizeAuthPath(certPath))"
        case .password(let ref):
            keyFingerprintInput = "pw:\(ref)"
        case .agent:
            keyFingerprintInput = "agent"
        case .none:
            keyFingerprintInput = "none"
        }
        let keyFingerprint = shortSHA256(keyFingerprintInput)

        let proxyRaw = session.proxyCommand?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let proxyCommandHash = shortSHA256(proxyRaw.isEmpty ? "none" : proxyRaw)

        return ConnectionKey(
            user: normalizedUser,
            host: normalizedHost,
            port: session.port,
            jumpChainHash: jumpChainHash,
            keyFingerprint: keyFingerprint,
            proxyCommandHash: proxyCommandHash
        )
    }

    private static func normalizeAuthPath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("~/") {
            return FileManager.default.homeDirectoryForCurrentUser.path + "/" + String(trimmed.dropFirst(2))
        }
        if trimmed == "~" {
            return FileManager.default.homeDirectoryForCurrentUser.path
        }
        return trimmed
    }

    private static func shortSHA256(_ value: String) -> String {
        let digest = SHA256.hash(data: Data(value.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private static func destinationHost(for session: Session) -> String {
        let trimmed = session.host.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") && trimmed.count >= 2 {
            return String(trimmed.dropFirst().dropLast())
        }
        return trimmed
    }

    // MARK: - Lease Lifecycle

    private static let teardownQueue = DispatchQueue(
        label: "com.apexterm.controlmaster.teardown",
        qos: .utility,
        attributes: .concurrent
    )
    private var nextGeneration: UInt64 = 0

    public func acquireSocket(
        for session: Session,
        resolvedJumpHops: [Session] = [],
        distributionChannel: DistributionChannel = .current,
        sandboxHomeURL: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true),
        sandboxTemporaryURL: URL = FileManager.default.temporaryDirectory,
        bridgeExecutableURL: URL = URL(fileURLWithPath: Bundle.main.bundlePath + "/Contents/MacOS/ApexSSHBridge")
    ) -> Lease {
        let key = Self.makeKey(for: session, resolvedJumpHops: resolvedJumpHops)
        let leaseID = UUID()
        let destination = "\(session.username)@\(Self.destinationHost(for: session))"

        lock.lock()
        defer { lock.unlock() }

        if var existing = entries[key] {
            existing.leaseIDs.insert(leaseID)
            entries[key] = existing
            return Lease(
                id: leaseID,
                key: key,
                shortID: existing.shortID,
                socketPath: existing.socketPath,
                controlSocketOption: existing.controlSocketOption,
                canUseControlSocket: existing.canUseControlSocket
            )
        }

        nextGeneration &+= 1
        let genSuffix = String(nextGeneration % 1296, radix: 36)
        let sandboxGenChar = String(nextGeneration % 36, radix: 36)
        let sandboxPaths = SandboxSSHPaths(
            home: sandboxHomeURL,
            temporary: sandboxTemporaryURL,
            identifier: String(key.sandboxHexIdentifier.prefix(5)) + sandboxGenChar
        )

        let shortID: String
        let socketPath: String
        let controlOpt: String
        let canUseSocket: Bool

        if distributionChannel == .appStore {
            shortID = sandboxPaths.controlSocket.lastPathComponent
            socketPath = sandboxPaths.controlSocket.path
            controlOpt = sandboxPaths.controlSocketOption
            canUseSocket = sandboxPaths.canUseControlSocket
        } else {
            shortID = "\(key.directSocketIdentifier)-\(genSuffix)"
            let url = directSocketDirectory.appendingPathComponent(shortID, isDirectory: false)
            socketPath = url.path
            canUseSocket = socketPath.utf8.count + 17 < 104
            controlOpt = canUseSocket ? "ControlPath=" + SandboxSSHEnvironment.quotedPath(socketPath) : "ControlPath=none"
        }

        let entry = PoolEntry(
            leaseIDs: [leaseID],
            shortID: shortID,
            socketPath: socketPath,
            controlSocketOption: controlOpt,
            canUseControlSocket: canUseSocket,
            destination: destination,
            port: session.port,
            distributionChannel: distributionChannel,
            bridgeExecutableURL: bridgeExecutableURL,
            sandboxPaths: sandboxPaths
        )
        entries[key] = entry

        return Lease(
            id: leaseID,
            key: key,
            shortID: shortID,
            socketPath: socketPath,
            controlSocketOption: controlOpt,
            canUseControlSocket: canUseSocket
        )
    }

    /// Force-evicts a broken/unresponsive pooled ControlMaster entry even if sibling tabs still hold leases,
    /// scheduling immediate teardown so subsequent reconnects acquire a fresh generation socket without livelocking.
    public func invalidateSocket(for key: ConnectionKey, expectedSocketPath: String? = nil) {
        let evicted: PoolEntry? = {
            lock.lock()
            defer { lock.unlock() }
            guard let entry = entries[key] else { return nil }
            if let expectedSocketPath, entry.socketPath != expectedSocketPath {
                return nil
            }
            entries.removeValue(forKey: key)
            creationGates.removeValue(forKey: key)
            return entry
        }()
        guard let entry = evicted else { return }
        teardownHandler(
            entry.socketPath,
            entry.controlSocketOption,
            entry.destination,
            entry.port,
            entry.distributionChannel,
            entry.bridgeExecutableURL,
            entry.sandboxPaths
        )
    }

    public func releaseSocket(_ lease: Lease) {
        releaseSocket(for: lease.key, leaseID: lease.id)
    }

    public func releaseSocketAsync(_ lease: Lease) async {
        await releaseSocketAsync(for: lease.key, leaseID: lease.id)
    }

    private func removeLeaseEntry(for key: ConnectionKey, leaseID: UUID) -> PoolEntry? {
        lock.lock()
        defer { lock.unlock() }
        guard var entry = entries[key] else { return nil }
        guard entry.leaseIDs.remove(leaseID) != nil else { return nil }
        if entry.leaseIDs.isEmpty {
            entries.removeValue(forKey: key)
            creationGates.removeValue(forKey: key)
            return entry
        }
        entries[key] = entry
        return nil
    }

    public func releaseSocket(for key: ConnectionKey, leaseID: UUID) {
        if let entry = removeLeaseEntry(for: key, leaseID: leaseID) {
            teardownHandler(
                entry.socketPath,
                entry.controlSocketOption,
                entry.destination,
                entry.port,
                entry.distributionChannel,
                entry.bridgeExecutableURL,
                entry.sandboxPaths
            )
        }
    }

    public func releaseSocketAsync(for key: ConnectionKey, leaseID: UUID) async {
        guard let entry = removeLeaseEntry(for: key, leaseID: leaseID) else { return }
        if usesCustomTeardownHandler {
            teardownHandler(
                entry.socketPath,
                entry.controlSocketOption,
                entry.destination,
                entry.port,
                entry.distributionChannel,
                entry.bridgeExecutableURL,
                entry.sandboxPaths
            )
            return
        }
        await withCheckedContinuation { continuation in
            Self.teardownQueue.async {
                Self.performControlSocketExitSync(
                    socketPath: entry.socketPath,
                    controlOption: entry.controlSocketOption,
                    destination: entry.destination,
                    port: entry.port,
                    distributionChannel: entry.distributionChannel,
                    bridgeExecutableURL: entry.bridgeExecutableURL,
                    sandboxPaths: entry.sandboxPaths
                )
                continuation.resume()
            }
        }
    }

    /// Closes all managed ControlMaster sockets (e.g. on application termination or user disabling pooling).
    /// Pass `synchronous: true` during app exit so `ssh -O exit` finishes before the process exits.
    public func closeAll(synchronous: Bool = false) {
        let drained: [PoolEntry] = {
            lock.lock()
            defer { lock.unlock() }
            let all = Array(entries.values)
            entries.removeAll()
            creationGates.removeAll()
            return all
        }()

        guard !drained.isEmpty else { return }

        if synchronous && !usesCustomTeardownHandler {
            let group = DispatchGroup()
            for entry in drained {
                guard entry.controlSocketOption != "ControlPath=none",
                      FileManager.default.fileExists(atPath: entry.socketPath) else {
                    continue
                }
                group.enter()
                Self.teardownQueue.async {
                    Self.performControlSocketExitSync(
                        socketPath: entry.socketPath,
                        controlOption: entry.controlSocketOption,
                        destination: entry.destination,
                        port: entry.port,
                        distributionChannel: entry.distributionChannel,
                        bridgeExecutableURL: entry.bridgeExecutableURL,
                        sandboxPaths: entry.sandboxPaths
                    )
                    group.leave()
                }
            }
            _ = group.wait(timeout: .now() + 2.0)
            return
        }

        for entry in drained {
            teardownHandler(
                entry.socketPath,
                entry.controlSocketOption,
                entry.destination,
                entry.port,
                entry.distributionChannel,
                entry.bridgeExecutableURL,
                entry.sandboxPaths
            )
        }
    }

    /// Returns the shared per-`ConnectionKey` creation gate that serializes initial ControlMaster
    /// socket establishment across all sessions sharing the same pooled connection key.
    func creationGate(for key: ConnectionKey) -> ControlSocketGate {
        lock.lock()
        defer { lock.unlock() }
        if let existing = creationGates[key] {
            return existing
        }
        let gate = ControlSocketGate()
        creationGates[key] = gate
        return gate
    }

    /// Runs `operation` while holding the per-`ConnectionKey` creation gate to avoid concurrent
    /// ControlMaster spawn races across tabs, probes, and SFTP operations sharing a pooled socket.
    public func withCreationGate<T>(
        for key: ConnectionKey,
        operation: () async throws -> T
    ) async rethrows -> T {
        let gate = creationGate(for: key)
        await gate.acquire()
        do {
            let value = try await operation()
            await gate.release()
            return value
        } catch {
            await gate.release()
            throw error
        }
    }

    public func activeLeaseCount(for key: ConnectionKey) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return entries[key]?.leaseIDs.count ?? 0
    }

    public func activeLeaseCount(for session: Session, resolvedJumpHops: [Session] = []) -> Int {
        activeLeaseCount(for: Self.makeKey(for: session, resolvedJumpHops: resolvedJumpHops))
    }

    public func hasActiveSocket(for session: Session, resolvedJumpHops: [Session] = []) -> Bool {
        let key = Self.makeKey(for: session, resolvedJumpHops: resolvedJumpHops)
        lock.lock()
        let entry = entries[key]
        lock.unlock()
        guard let entry, !entry.leaseIDs.isEmpty, entry.canUseControlSocket else { return false }
        return FileManager.default.fileExists(atPath: entry.socketPath)
    }

    public var activeSocketCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    public var totalActiveLeaseCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.values.reduce(0) { $0 + $1.leaseIDs.count }
    }

    static func defaultPerformControlSocketExit(
        socketPath: String,
        controlOption: String,
        destination: String,
        port: Int,
        distributionChannel: DistributionChannel,
        bridgeExecutableURL: URL,
        sandboxPaths: SandboxSSHPaths
    ) {
        guard controlOption != "ControlPath=none",
              FileManager.default.fileExists(atPath: socketPath) else {
            return
        }
        teardownQueue.async {
            Self.performControlSocketExitSync(
                socketPath: socketPath,
                controlOption: controlOption,
                destination: destination,
                port: port,
                distributionChannel: distributionChannel,
                bridgeExecutableURL: bridgeExecutableURL,
                sandboxPaths: sandboxPaths
            )
        }
    }

    private static func performControlSocketExitSync(
        socketPath: String,
        controlOption: String,
        destination: String,
        port: Int,
        distributionChannel: DistributionChannel,
        bridgeExecutableURL: URL,
        sandboxPaths: SandboxSSHPaths
    ) {
        guard controlOption != "ControlPath=none",
              FileManager.default.fileExists(atPath: socketPath) else {
            return
        }
        let proc = Process()
        let args = ["-O", "exit", "-o", controlOption, "-p", "\(port)", "--", destination]
        var grants: ChildProcessFileGrants?
        if distributionChannel == .appStore,
           FileManager.default.isExecutableFile(atPath: bridgeExecutableURL.path) {
            do {
                try sandboxPaths.prepare()
                let preparedArgs = try sandboxPaths.arguments(prependingTo: args, tool: "ssh")
                let createdGrants = try ChildProcessFileGrants(files: [], authentication: nil)
                grants = createdGrants
                proc.executableURL = bridgeExecutableURL
                proc.arguments = ["--tool", "ssh"] + preparedArgs
                var env = ProcessInfo.processInfo.environment
                env[ChildProcessFileGrants.environmentKey] = createdGrants.fileURL.path
                proc.environment = env
            } catch {
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
                proc.arguments = args
            }
        } else {
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            proc.arguments = args
        }
        defer { grants?.close() }
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        if (try? proc.run()) != nil {
            for _ in 0..<30 where proc.isRunning {
                usleep(10_000)
            }
            if proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
                proc.waitUntilExit()
            }
        }
        try? FileManager.default.removeItem(atPath: socketPath)
    }
}
