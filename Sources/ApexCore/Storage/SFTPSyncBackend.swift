import Foundation
import Darwin
import os

/// Captured stdout, stderr, and exit code from an SSH command invocation used by `SFTPSyncBackend`.
public struct SyncSSHExecutionResult: Equatable, Sendable {
    public let exitCode: Int32
    public let stdout: Data
    public let stderr: Data

    public init(exitCode: Int32, stdout: Data = Data(), stderr: Data = Data()) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }

    public var stderrText: String {
        String(decoding: stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var stdoutText: String {
        String(decoding: stdout, as: UTF8.self)
    }
}

/// Injectable command executor protocol for `SFTPSyncBackend` (enabling zero-flakiness hermetic unit tests).
public protocol SyncSSHCommandExecutor: Sendable {
    func execute(
        executablePath: String,
        arguments: [String],
        environment: [String: String],
        stdinData: Data?
    ) async throws -> SyncSSHExecutionResult
}

/// Production `Process`-based SSH executor draining stdout/stderr concurrently without pipe deadlock,
/// with explicit task cancellation propagation and execution timeout to prevent unbounded sync hangs.
public final class ProcessSyncSSHCommandExecutor: SyncSSHCommandExecutor, @unchecked Sendable {
    public let timeoutSeconds: TimeInterval

    public init(timeoutSeconds: TimeInterval = 45.0) {
        self.timeoutSeconds = max(1.0, timeoutSeconds)
    }

    public func execute(
        executablePath: String,
        arguments: [String],
        environment: [String: String],
        stdinData: Data?
    ) async throws -> SyncSSHExecutionResult {
        struct ExecutionState {
            var process: Process?
            var cancelled: Bool = false
            var timedOut: Bool = false
        }
        let state = OSAllocatedUnfairLock<ExecutionState>(initialState: ExecutionState())
        let timeoutSeconds = self.timeoutSeconds

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    if state.withLock({ $0.cancelled }) {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: executablePath)
                    process.arguments = arguments
                    if !environment.isEmpty {
                        var env = ProcessInfo.processInfo.environment
                        for (k, v) in environment { env[k] = v }
                        process.environment = env
                    }

                    let stdoutPipe = Pipe()
                    let stderrPipe = Pipe()
                    let stdinPipe = Pipe()
                    process.standardOutput = stdoutPipe
                    process.standardError = stderrPipe
                    process.standardInput = stdinPipe

                    let alreadyCancelled = state.withLock { st -> Bool in
                        if st.cancelled { return true }
                        st.process = process
                        return false
                    }
                    if alreadyCancelled {
                        try? stdoutPipe.fileHandleForWriting.close()
                        try? stderrPipe.fileHandleForWriting.close()
                        try? stdinPipe.fileHandleForWriting.close()
                        continuation.resume(throwing: CancellationError())
                        return
                    }

                    do {
                        try process.run()
                    } catch {
                        state.withLock { $0.process = nil }
                        try? stdoutPipe.fileHandleForWriting.close()
                        try? stderrPipe.fileHandleForWriting.close()
                        try? stdinPipe.fileHandleForWriting.close()
                        continuation.resume(throwing: error)
                        return
                    }
                    try? stdoutPipe.fileHandleForWriting.close()
                    try? stderrPipe.fileHandleForWriting.close()

                    let timeoutTimer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                    timeoutTimer.schedule(deadline: .now() + timeoutSeconds)
                    timeoutTimer.setEventHandler {
                        let procToKill = state.withLock { st -> Process? in
                            st.timedOut = true
                            return st.process
                        }
                        if let proc = procToKill, proc.isRunning {
                            proc.terminate()
                            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.15) {
                                if proc.isRunning {
                                    kill(proc.processIdentifier, SIGKILL)
                                }
                            }
                        }
                    }
                    timeoutTimer.resume()
                    defer { timeoutTimer.cancel() }

                    if state.withLock({ $0.cancelled }), process.isRunning {
                        process.terminate()
                    }

                    let group = DispatchGroup()
                    final class DataBox: @unchecked Sendable {
                        var stdout = Data()
                        var stderr = Data()
                    }
                    let box = DataBox()

                    group.enter()
                    DispatchQueue.global(qos: .utility).async {
                        box.stdout = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                        group.leave()
                    }

                    group.enter()
                    DispatchQueue.global(qos: .utility).async {
                        box.stderr = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                        group.leave()
                    }

                    if let stdinData, !stdinData.isEmpty {
                        do {
                            try stdinPipe.fileHandleForWriting.write(contentsOf: stdinData)
                        } catch {
                            // Process may have exited early; wait for exit status and stderr
                        }
                    }
                    try? stdinPipe.fileHandleForWriting.close()

                    process.waitUntilExit()
                    group.wait()
                    let finalState = state.withLock { st -> (cancelled: Bool, timedOut: Bool) in
                        st.process = nil
                        return (st.cancelled, st.timedOut)
                    }

                    if finalState.cancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    if finalState.timedOut {
                        continuation.resume(throwing: iCloudSyncError.cloudUnavailable("SFTP 同步远端命令执行超时（>\(Int(timeoutSeconds))s），已中止防止同步阻塞"))
                        return
                    }

                    continuation.resume(returning: SyncSSHExecutionResult(
                        exitCode: process.terminationStatus,
                        stdout: box.stdout,
                        stderr: box.stderr
                    ))
                }
            }
        } onCancel: {
            let proc = state.withLock { st -> Process? in
                st.cancelled = true
                return st.process
            }
            if let proc, proc.isRunning {
                proc.terminate()
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.15) {
                    if proc.isRunning {
                        kill(proc.processIdentifier, SIGKILL)
                    }
                }
            }
        }
    }
}

/// Validation errors for custom SFTP sync configuration.
public enum SFTPSyncValidationError: LocalizedError, Equatable, Sendable {
    case invalidEndpoint(String)
    case invalidRemotePath(String)
    case sessionNotFound
    case sshpassUnavailable

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint(let detail):
            return "SFTP 同步服务器配置无效：\(detail)"
        case .invalidRemotePath(let detail):
            return "SFTP 远端路径无效：\(detail)"
        case .sessionNotFound:
            return "所选的关联主机配置已不存在，请重新选择主机或手动填写服务器参数"
        case .sshpassUnavailable:
            return "当前环境未找到 sshpass 工具，密码认证无法非交互执行；建议改用 SSH 私钥或 SSH Agent 认证"
        }
    }
}

/// Multi-source cloud storage backend backed by a user-specified SSH/SFTP server
/// with atomic remote staging (`<path>.tmp.<UUID>` + `chmod 600` + `.bak` backup + `mv -f`).
public final class SFTPSyncBackend: CloudStorageBackend, @unchecked Sendable {
    private static let remoteFileNotFoundExitCode: Int32 = 44

    public let config: SFTPSyncConfig
    private let sessionResolver: @Sendable (UUID) -> Session?
    private let credentialStore: SyncCredentialStore
    private let executor: SyncSSHCommandExecutor
    private let sshpassPathOverride: String?

    private let stateLock = NSLock()
    private var _lastModified: Date?

    public var sourceType: SyncSourceType { .customSFTP }

    public var backendDisplayName: String {
        if let resolved = try? resolvedEndpoint() {
            return "SFTP · \(resolved.host)"
        }
        let trimmed = config.host.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? SyncSourceType.customSFTP.displayName : "SFTP · \(trimmed)"
    }

    public init(
        config: SFTPSyncConfig,
        sessionResolver: (@Sendable (UUID) -> Session?)? = nil,
        credentialStore: SyncCredentialStore = KeychainSyncCredentialStore.shared,
        executor: SyncSSHCommandExecutor = ProcessSyncSSHCommandExecutor(),
        sshpassPathOverride: String? = nil
    ) {
        self.config = config
        self.sessionResolver = sessionResolver ?? { _ in nil }
        self.credentialStore = credentialStore
        self.executor = executor
        self.sshpassPathOverride = sshpassPathOverride
    }

    // MARK: - Strict Path & Endpoint Validation + POSIX Quoting

    private static let forbiddenPathChars = CharacterSet(charactersIn: "`$;|&<>\\\r\n\0")

    /// Validates a remote SFTP file path against path traversal (`..`), shell metacharacters, and control bytes.
    public static func validateRemotePath(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 1024 else {
            throw SFTPSyncValidationError.invalidRemotePath("路径不能为空且长度不得超过 1024 字符")
        }
        guard trimmed.rangeOfCharacter(from: forbiddenPathChars) == nil else {
            throw SFTPSyncValidationError.invalidRemotePath("路径包含禁止的 Shell 元字符或控制字符")
        }
        for scalar in trimmed.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F {
                throw SFTPSyncValidationError.invalidRemotePath("路径包含非法控制字符")
            }
        }
        guard trimmed.hasPrefix("/") || trimmed.hasPrefix("~/") else {
            throw SFTPSyncValidationError.invalidRemotePath("路径必须以 '/' 或 '~/' 开头")
        }
        guard !trimmed.hasSuffix("/") else {
            throw SFTPSyncValidationError.invalidRemotePath("路径必须指向具体文件而非目录")
        }
        let body = trimmed.hasPrefix("~/") ? String(trimmed.dropFirst(2)) : String(trimmed.dropFirst(1))
        let segments = body.split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.isEmpty else {
            throw SFTPSyncValidationError.invalidRemotePath("文件路径不完整")
        }
        for seg in segments {
            if seg.isEmpty || seg == "." || seg == ".." {
                throw SFTPSyncValidationError.invalidRemotePath("路径禁止包含空段、'.' 或 '..' 路径穿越")
            }
        }
        return trimmed
    }

    /// Quotes a validated remote path for safe POSIX `sh` execution, preserving `$HOME` expansion for `~/...`.
    public static func posixQuotedRemotePath(_ validatedPath: String) -> String {
        if validatedPath.hasPrefix("~/") {
            let sub = String(validatedPath.dropFirst(2))
            return "\"$HOME\"/\(SessionStartupHelper.shellSingleQuoted(sub))"
        }
        return SessionStartupHelper.shellSingleQuoted(validatedPath)
    }

    public static func validateEndpoint(host: String, port: Int, username: String) throws {
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let u = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty else {
            throw SFTPSyncValidationError.invalidEndpoint("主机地址不能为空")
        }
        guard !u.isEmpty else {
            throw SFTPSyncValidationError.invalidEndpoint("用户名不能为空")
        }
        guard (1...65535).contains(port) else {
            throw SFTPSyncValidationError.invalidEndpoint("端口必须在 1–65535 之间")
        }
        guard !h.hasPrefix("-"), !u.hasPrefix("-") else {
            throw SFTPSyncValidationError.invalidEndpoint("主机名和用户名不能以 '-' 开头")
        }
        let badChars = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "`$;|&<>()\0"))
        guard h.rangeOfCharacter(from: badChars) == nil, u.rangeOfCharacter(from: badChars) == nil else {
            throw SFTPSyncValidationError.invalidEndpoint("主机名或用户名包含非法字符")
        }
    }

    // MARK: - Remote Atomic Shell Commands & SSH Argument Builder

    public static func buildReadCommand(quotedRemotePath: String) -> String {
        "target=\(quotedRemotePath); if [ ! -f \"$target\" ]; then exit \(remoteFileNotFoundExitCode); fi; cat -- \"$target\""
    }

    /// Stages payload into `<target>.tmp.<UUID>` (`chmod 600`), backs up existing `<target>` to `<target>.bak`,
    /// and atomically swaps via `mv -f`. Any failure before `mv -f` triggers `trap` cleanup leaving `<target>` untouched.
    public static func buildAtomicWriteCommand(quotedRemotePath: String, tempSuffix: String = UUID().uuidString) -> String {
        let safeSuffix = tempSuffix.filter { $0.isLetter || $0.isNumber || $0 == "-" }
        let effectiveSuffix = safeSuffix.isEmpty ? UUID().uuidString : safeSuffix
        return """
        set -e; umask 077; \
        target=\(quotedRemotePath); \
        dir=$(dirname -- "$target"); \
        mkdir -p -- "$dir"; chmod 700 -- "$dir" 2>/dev/null || true; \
        tmp="${target}.tmp.\(effectiveSuffix)"; \
        bak="${target}.bak"; \
        trap 'rm -f -- "$tmp"' EXIT; \
        cat > "$tmp"; \
        chmod 600 -- "$tmp"; \
        if [ -f "$target" ]; then cp -p -- "$target" "$bak" 2>/dev/null || cp -- "$target" "$bak"; chmod 600 -- "$bak" 2>/dev/null || true; fi; \
        mv -f -- "$tmp" "$target"
        """
    }

    public static func buildTestConnectionCommand(quotedRemotePath: String) -> String {
        "set -e; target=\(quotedRemotePath); dir=$(dirname -- \"$target\"); mkdir -p -- \"$dir\"; [ -w \"$dir\" ] && printf 'AETHER_SYNC_OK\\n'"
    }

    public static func buildCorruptedBackupCommand(quotedRemotePath: String, timestamp: String) -> String {
        let safeStamp = timestamp.filter { $0.isNumber || $0 == "_" }
        return "target=\(quotedRemotePath); if [ -f \"$target\" ]; then cp -p -- \"$target\" \"${target}.corrupted.\(safeStamp)\" 2>/dev/null || cp -- \"$target\" \"${target}.corrupted.\(safeStamp)\"; chmod 600 -- \"${target}.corrupted.\(safeStamp)\" 2>/dev/null || true; fi"
    }

    public static func buildSSHArguments(
        host: String,
        port: Int,
        username: String,
        privateKeyPath: String?,
        certificatePath: String?,
        useBatchMode: Bool,
        advancedOptions: [String],
        remoteCommand: String
    ) -> [String] {
        var args: [String] = [
            "-T",
            "-o", "ConnectTimeout=12",
            "-o", "StrictHostKeyChecking=accept-new",
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=3"
        ]
        if useBatchMode {
            args.append(contentsOf: ["-o", "BatchMode=yes"])
        }
        if let certPath = certificatePath?.trimmingCharacters(in: .whitespacesAndNewlines), !certPath.isEmpty {
            let expandedCert = SSHTunnelManager.expandPath(certPath)
            let formattedCert = expandedCert.contains(where: { $0.isWhitespace || $0 == "\"" || $0 == "\\" })
                ? SandboxSSHEnvironment.quotedPath(expandedCert)
                : expandedCert
            args.append(contentsOf: ["-o", "CertificateFile=\(formattedCert)"])
        }
        if let keyPath = privateKeyPath?.trimmingCharacters(in: .whitespacesAndNewlines), !keyPath.isEmpty {
            args.append(contentsOf: ["-i", SSHTunnelManager.expandPath(keyPath)])
        }
        args.append(contentsOf: advancedOptions)
        args.append(contentsOf: ["-p", "\(port)"])
        let cleanHost = stripIPv6Brackets(host)
        args.append("--")
        args.append("\(username)@\(cleanHost)")
        args.append(remoteCommand)
        return args
    }

    private static func stripIPv6Brackets(_ host: String) -> String {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") && trimmed.count > 2 {
            return String(trimmed.dropFirst().dropLast())
        }
        return trimmed
    }

    // MARK: - CloudStorageBackend Conformance

    public func isCloudAvailable() -> Bool {
        (try? resolvedEndpoint()) != nil && (try? Self.validateRemotePath(config.remotePath)) != nil
    }

    public func isCloudAvailableAsync() async -> Bool {
        isCloudAvailable()
    }

    public func cloudVaultURL() -> URL? {
        guard let ep = try? resolvedEndpoint(),
              let path = try? Self.validateRemotePath(config.remotePath) else {
            return nil
        }
        return URL(string: "sftp://\(ep.username)@\(ep.host):\(ep.port)\(path.hasPrefix("/") ? path : "/\(path)")")
    }

    public func lastModifiedDate() -> Date? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _lastModified
    }

    public func readPayloadDataAsync() async throws -> Data? {
        let ep = try resolvedEndpoint()
        let validatedPath = try Self.validateRemotePath(config.remotePath)
        let quoted = Self.posixQuotedRemotePath(validatedPath)
        let cmd = Self.buildReadCommand(quotedRemotePath: quoted)

        let res = try await runSSH(endpoint: ep, remoteCommand: cmd, stdinData: nil)
        if res.exitCode == Self.remoteFileNotFoundExitCode {
            return nil
        }
        guard res.exitCode == 0 else {
            let errDetail = ApexLog.sanitize(res.stderrText)
            throw iCloudSyncError.cloudUnavailable(
                "读取 SFTP 远端文件失败 (exit \(res.exitCode))\(errDetail.isEmpty ? "" : "：\(errDetail)")"
            )
        }
        stateLock.withLock {
            _lastModified = Date()
        }
        return res.stdout
    }

    public func writePayloadDataAsync(_ data: Data) async throws {
        let ep = try resolvedEndpoint()
        let validatedPath = try Self.validateRemotePath(config.remotePath)
        let quoted = Self.posixQuotedRemotePath(validatedPath)
        let cmd = Self.buildAtomicWriteCommand(quotedRemotePath: quoted, tempSuffix: UUID().uuidString)

        let res = try await runSSH(endpoint: ep, remoteCommand: cmd, stdinData: data)
        guard res.exitCode == 0 else {
            let errDetail = ApexLog.sanitize(res.stderrText)
            throw iCloudSyncError.writeFailed(
                "原子写入 SFTP 远端文件失败 (exit \(res.exitCode))\(errDetail.isEmpty ? "" : "：\(errDetail)")"
            )
        }
        stateLock.withLock {
            _lastModified = Date()
        }
    }

    public func readPayloadData() throws -> Data? {
        try runAsyncBlocking { try await self.readPayloadDataAsync() }
    }

    public func writePayloadData(_ data: Data) throws {
        try runAsyncBlocking { try await self.writePayloadDataAsync(data) }
    }

    public func removePayloadData() throws {
        // Explicit removal is not required for standard sync cycles
    }

    @discardableResult
    public func backupCorruptedPayload(_ rawData: Data) async -> URL? {
        guard let ep = try? resolvedEndpoint(),
              let validatedPath = try? Self.validateRemotePath(config.remotePath) else {
            return nil
        }
        let quoted = Self.posixQuotedRemotePath(validatedPath)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let cmd = Self.buildCorruptedBackupCommand(quotedRemotePath: quoted, timestamp: formatter.string(from: Date()))
        _ = try? await runSSH(endpoint: ep, remoteCommand: cmd, stdinData: nil)
        return nil
    }

    public func testConnection() async -> SyncConnectionTestResult {
        let start = Date()
        let ep: ResolvedEndpoint
        let validatedPath: String
        do {
            ep = try resolvedEndpoint()
            validatedPath = try Self.validateRemotePath(config.remotePath)
        } catch {
            return SyncConnectionTestResult(
                isSuccess: false,
                sourceType: .customSFTP,
                message: error.localizedDescription
            )
        }

        let quoted = Self.posixQuotedRemotePath(validatedPath)
        let cmd = Self.buildTestConnectionCommand(quotedRemotePath: quoted)
        do {
            let res = try await runSSH(endpoint: ep, remoteCommand: cmd, stdinData: nil)
            let latencyMs = max(0, Int(Date().timeIntervalSince(start) * 1000))
            if res.exitCode == 0 && res.stdoutText.contains("AETHER_SYNC_OK") {
                return SyncConnectionTestResult(
                    isSuccess: true,
                    sourceType: .customSFTP,
                    message: "SFTP 服务器 \(ep.host):\(ep.port) 连通且目录可写",
                    detail: "远端路径：\(validatedPath)",
                    latencyMs: latencyMs
                )
            }
            let detail = ApexLog.sanitize(res.stderrText)
            return SyncConnectionTestResult(
                isSuccess: false,
                sourceType: .customSFTP,
                message: "SFTP 连通性测试失败 (exit \(res.exitCode))",
                detail: detail.isEmpty ? "请检查 SSH 凭据及远端目录写权限" : detail,
                latencyMs: latencyMs
            )
        } catch {
            let latencyMs = max(0, Int(Date().timeIntervalSince(start) * 1000))
            return SyncConnectionTestResult(
                isSuccess: false,
                sourceType: .customSFTP,
                message: "无法连接 SFTP 服务器：\(error.localizedDescription)",
                latencyMs: latencyMs
            )
        }
    }

    // MARK: - Endpoint & Credential Resolution

    private struct ResolvedEndpoint {
        let host: String
        let port: Int
        let username: String
        let privateKeyPath: String?
        let certificatePath: String?
        let secret: String?
        let isPassphrase: Bool
        let advancedOptions: [String]
    }

    private func resolvedEndpoint() throws -> ResolvedEndpoint {
        if let sessionId = config.sessionId {
            guard let session = sessionResolver(sessionId) else {
                throw SFTPSyncValidationError.sessionNotFound
            }
            try Self.validateEndpoint(host: session.host, port: session.port, username: session.username)
            let advanced = SSHArgumentBuilder.buildAdvancedOptions(
                for: session,
                channel: .nonInteractiveSSH,
                resolvedJumpHops: []
            )
            var secret: String? = nil
            var isPassphrase = false
            switch session.authMethod {
            case .password(let ref):
                if !ref.isEmpty {
                    secret = (try? credentialStore.readSecret(forKey: ref))
                        ?? (KeychainStore.isManagedReference(ref) ? nil : ref)
                }
            case .privateKey(let keyRef, let passRef), .certificate(let keyRef, _, let passRef):
                isPassphrase = true
                if let passRef, !passRef.isEmpty {
                    secret = (try? credentialStore.readSecret(forKey: passRef))
                        ?? (KeychainStore.isManagedReference(passRef) ? nil : passRef)
                } else if let vaultPassRef = KeychainStore.vaultPassphraseReference(forPrivateKeyRef: keyRef) {
                    secret = try? credentialStore.readSecret(forKey: vaultPassRef)
                }
            default:
                break
            }
            return ResolvedEndpoint(
                host: session.host.trimmingCharacters(in: .whitespacesAndNewlines),
                port: session.port,
                username: session.username.trimmingCharacters(in: .whitespacesAndNewlines),
                privateKeyPath: session.privateKeyPath,
                certificatePath: session.certificatePath,
                secret: secret,
                isPassphrase: isPassphrase,
                advancedOptions: advanced
            )
        }

        try Self.validateEndpoint(host: config.host, port: config.port, username: config.username)
        let secret: String?
        let keyPath: String?
        let isPassphrase: Bool
        switch config.authMode {
        case .agent:
            secret = nil
            keyPath = nil
            isPassphrase = false
        case .privateKey:
            keyPath = config.privateKeyPath.trimmingCharacters(in: .whitespacesAndNewlines)
            secret = try? credentialStore.readSecret(forKey: config.keychainPassphraseRef)
            isPassphrase = true
        case .password:
            keyPath = nil
            secret = try? credentialStore.readSecret(forKey: config.keychainPasswordRef)
            isPassphrase = false
        }
        return ResolvedEndpoint(
            host: config.host.trimmingCharacters(in: .whitespacesAndNewlines),
            port: config.port,
            username: config.username.trimmingCharacters(in: .whitespacesAndNewlines),
            privateKeyPath: keyPath,
            certificatePath: nil,
            secret: secret,
            isPassphrase: isPassphrase,
            advancedOptions: []
        )
    }

    private func runSSH(endpoint: ResolvedEndpoint, remoteCommand: String, stdinData: Data?) async throws -> SyncSSHExecutionResult {
        let hasSecret = (endpoint.secret?.isEmpty == false)
        let wrappedCommand = "sh -c \(SessionStartupHelper.shellSingleQuoted(remoteCommand))"
        let sshArgs = Self.buildSSHArguments(
            host: endpoint.host,
            port: endpoint.port,
            username: endpoint.username,
            privateKeyPath: endpoint.privateKeyPath,
            certificatePath: endpoint.certificatePath,
            useBatchMode: !hasSecret,
            advancedOptions: endpoint.advancedOptions,
            remoteCommand: wrappedCommand
        )

        guard hasSecret, let secret = endpoint.secret else {
            return try await executor.execute(
                executablePath: "/usr/bin/ssh",
                arguments: sshArgs,
                environment: [:],
                stdinData: stdinData
            )
        }

        guard let sshpassBin = resolveSSHPassBinary() else {
            throw iCloudSyncError.cloudUnavailable(SFTPSyncValidationError.sshpassUnavailable.localizedDescription)
        }

        if let pwFile = Self.writePrivatePasswordFile(secret) {
            defer { Self.removePrivatePasswordFile(at: pwFile) }
            var args = ["-f", pwFile]
            if endpoint.isPassphrase { args.append(contentsOf: ["-P", "passphrase"]) }
            args.append("/usr/bin/ssh")
            args.append(contentsOf: sshArgs)
            return try await executor.execute(
                executablePath: sshpassBin,
                arguments: args,
                environment: [:],
                stdinData: stdinData
            )
        }

        // Fallback to -e via environment if secret contains newline (still zero secret in argv!)
        var args = ["-e"]
        if endpoint.isPassphrase { args.append(contentsOf: ["-P", "passphrase"]) }
        args.append("/usr/bin/ssh")
        args.append(contentsOf: sshArgs)
        return try await executor.execute(
            executablePath: sshpassBin,
            arguments: args,
            environment: ["SSHPASS": secret],
            stdinData: stdinData
        )
    }

    private func resolveSSHPassBinary() -> String? {
        if let override = sshpassPathOverride, FileManager.default.isExecutableFile(atPath: override) {
            return override
        }
        return Self.resolveBundledOrSystemSSHPass(
            bundleURL: Bundle.main.bundleURL,
            executableURL: Bundle.main.executableURL,
            resourceURL: Bundle.main.resourceURL
        )
    }

    public static func resolveBundledOrSystemSSHPass(
        bundleURL: URL = Bundle.main.bundleURL,
        executableURL: URL? = Bundle.main.executableURL,
        resourceURL: URL? = Bundle.main.resourceURL,
        includeSystemPaths: Bool? = nil
    ) -> String? {
        var candidates: [String] = [
            executableURL?.deletingLastPathComponent().appendingPathComponent("sshpass").path,
            bundleURL.appendingPathComponent("Contents/MacOS/sshpass").path,
            resourceURL?.appendingPathComponent("sshpass").path,
            bundleURL.appendingPathComponent("Contents/Resources/sshpass").path
        ].compactMap { $0 }
        let allowSystemFallback = includeSystemPaths ?? (
            DistributionChannel.current != .appStore && bundleURL.pathExtension.lowercased() != "app"
        )
        if allowSystemFallback {
            candidates.append(contentsOf: [
                "/opt/homebrew/bin/sshpass",
                "/usr/local/bin/sshpass",
                "/usr/bin/sshpass"
            ])
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private static func writePrivatePasswordFile(_ secret: String) -> String? {
        guard !secret.contains("\n"), !secret.contains("\r"), !secret.contains("\0") else {
            return nil
        }
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("apx-sync-pw-\(UUID().uuidString)")
            .path
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var bytes = Array((secret + "\n").utf8)
        defer {
            bytes.withUnsafeMutableBytes { buf in
                if let base = buf.baseAddress {
                    _ = memset_s(base, buf.count, 0, buf.count)
                }
            }
        }
        let written = bytes.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return Darwin.write(fd, base, raw.count)
        }
        guard written == bytes.count else {
            unlink(path)
            return nil
        }
        return path
    }

    private static func removePrivatePasswordFile(at path: String) {
        if let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.intValue,
           size > 0, size <= 65_536 {
            let fd = open(path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
            if fd >= 0 {
                let zeros = [UInt8](repeating: 0, count: size)
                _ = zeros.withUnsafeBytes { raw in
                    raw.baseAddress.map { Darwin.write(fd, $0, raw.count) } ?? 0
                }
                Darwin.close(fd)
            }
        }
        unlink(path)
    }

    private func runAsyncBlocking<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) throws -> T {
        let box = OSAllocatedUnfairLock<Result<T, Error>?>(initialState: nil)
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            do {
                let value = try await operation()
                box.withLock { $0 = .success(value) }
            } catch {
                box.withLock { $0 = .failure(error) }
            }
            sem.signal()
        }
        sem.wait()
        guard let result = box.withLock({ $0 }) else {
            throw iCloudSyncError.cloudUnavailable("SFTP 同步任务异常中止")
        }
        return try result.get()
    }
}
