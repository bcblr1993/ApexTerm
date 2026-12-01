import Foundation
import ApexCore

/// Result of executing a one-shot remote or local command
public struct SSHCommandResult: Sendable, Equatable {
    public let stdout: String
    public let stderr: String
    public let exitCode: Int32
    public let durationMs: Double

    public init(stdout: String, stderr: String, exitCode: Int32, durationMs: Double) {
        self.stdout = stdout
        self.stderr = stderr
        self.exitCode = exitCode
        self.durationMs = durationMs
    }
}

/// Connection state of an SSH session
public enum SSHConnectionState: Sendable, Equatable {
    case disconnected
    case connecting(step: String)
    case connected
    case failed(String)
}

/// Protocol defining the SSH Client engine capabilities
public protocol SSHSessionProtocol: AnyObject, Sendable {
    var session: Session { get }
    var connectionState: SSHConnectionState { get }
    
    /// Connect to remote host
    func connect() async throws
    
    /// Disconnect from remote host
    func disconnect() async
    
    /// Send user keystrokes / input to remote PTY
    func sendInput(_ data: Data) async throws
    
    /// Immediate zero-latency synchronous write to PTY file descriptor
    func sendInputSync(_ data: Data)
    
    /// Resize remote PTY window (cols, rows)
    func resizeTerminal(columns: Int, rows: Int) async throws
    
    // SFTP subsystem
    func listDirectory(path: String) async throws -> [SFTPItem]
    func downloadFile(remotePath: String, localURL: URL, progress: @Sendable @escaping (Double) -> Void) async throws
    func uploadFile(localURL: URL, remotePath: String, progress: @Sendable @escaping (Double) -> Void) async throws
    func removeFile(remotePath: String) async throws
    func removeDirectory(remotePath: String, recursive: Bool) async throws
    func createDirectory(remotePath: String) async throws
    func createFile(remotePath: String) async throws
    func rename(oldPath: String, newPath: String) async throws
    func changePermissions(remotePath: String, permissions: String) async throws
    
    /// Executes a one-shot command (remote over SSH or local shell)
    func executeCommand(_ command: String) async throws -> String

    /// Executes a one-shot command and captures stdout, stderr, exitCode, and elapsed milliseconds
    func executeCommandWithResult(_ command: String) async throws -> SSHCommandResult
    
    /// TERM advertised to the PTY on the next connect
    var terminalType: TerminalType { get }
    
    /// Overrides the TERM used by subsequent connects without rebuilding the client
    func setTerminalType(_ type: TerminalType)
    
    /// Overrides per-session shell integration preference (`nil` inherits global AppSettings)
    func setShellIntegrationEnabled(_ enabled: Bool?)
    
    /// Whether the most recent disconnect was intentionally initiated by the user (e.g. typing `exit`/`logout`/`Ctrl+D` or closing the tab)
    var wasUserInitiatedDisconnect: Bool { get }
    
    /// Tests connectivity and credential authentication to the target host
    func testConnection() async -> SSHTestConnectionResult
    
    // Callbacks
    func setOutputHandler(_ handler: @Sendable @escaping (Data) -> Void)
    func setMetricsHandler(_ handler: @Sendable @escaping (ServerMetricsSnapshot) -> Void)
    func setDirectoryChangeHandler(_ handler: @Sendable @escaping (String) -> Void)
    func setStateChangeHandler(_ handler: @Sendable @escaping (SSHConnectionState) -> Void)
}

public extension SSHSessionProtocol {
    var isConnected: Bool {
        if case .connected = connectionState { return true }
        return false
    }
    
    func executeCommand(_ command: String) async throws -> String {
        return ""
    }

    func executeCommandWithResult(_ command: String) async throws -> SSHCommandResult {
        let startNs = DispatchTime.now().uptimeNanoseconds
        let output = try await executeCommand(command)
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
        return SSHCommandResult(stdout: output, stderr: "", exitCode: 0, durationMs: elapsedMs)
    }
    
    func setStateChangeHandler(_ handler: @Sendable @escaping (SSHConnectionState) -> Void) {}
    var terminalType: TerminalType { session.terminalType }
    func setTerminalType(_ type: TerminalType) {}
    func setShellIntegrationEnabled(_ enabled: Bool?) {}
    var wasUserInitiatedDisconnect: Bool { false }
    func sendInputSync(_ data: Data) {
        Task { try? await sendInput(data) }
    }
    
    func testConnection() async -> SSHTestConnectionResult {
        SSHTestConnectionResult(isSuccess: false, latencyMs: 0, errorMessage: "Not implemented")
    }
    
    func removeFile(remotePath: String) async throws {}
    func removeDirectory(remotePath: String, recursive: Bool) async throws {}
    func createDirectory(remotePath: String) async throws {}
    func createFile(remotePath: String) async throws {}
    func rename(oldPath: String, newPath: String) async throws {}
    func changePermissions(remotePath: String, permissions: String) async throws {}
}

public extension SFTPInspectorHelper {
    /// Computes the remote file checksum over the SSH command channel and parses the hex digest.
    static func computeRemoteChecksum(
        for item: SFTPItem,
        algorithm: SFTPChecksumAlgorithm,
        session: SSHSessionProtocol?
    ) async -> String? {
        guard !item.isDirectory, let session = session, session.isConnected else { return nil }
        let cmd = buildChecksumCommand(remotePath: item.path, algorithm: algorithm)
        guard let output = try? await session.executeCommand(cmd) else { return nil }
        return parseChecksumOutput(output, algorithm: algorithm)
    }
}
