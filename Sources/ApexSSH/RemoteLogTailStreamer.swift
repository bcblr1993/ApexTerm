import Foundation
import ApexCore
import os

#if canImport(Darwin)
import Darwin
#endif

/// Single line entry displayed by `RemoteLogTailSheet`.
public struct RemoteLogLine: Identifiable, Sendable, Equatable {
    public let id: Int
    public let text: String

    public init(id: Int, text: String) {
        self.id = id
        self.text = text
    }
}

/// Lifecycle state for a remote `tail -n 500 -F` stream.
public enum RemoteLogTailState: Equatable, Sendable {
    case idle
    case connecting
    case streaming
    case paused
    case stopped
    case failed(String)

    public var isActive: Bool {
        switch self {
        case .connecting, .streaming, .paused:
            return true
        case .idle, .stopped, .failed:
            return false
        }
    }
}

/// Real-time remote log tail streamer (`tail -n 500 -F -- <quotedPath>`) with ANSI stripping,
/// bounded ring buffer, pause/resume buffering, live keyword/regex filter, and clean process termination.
@MainActor
public final class RemoteLogTailStreamer: ObservableObject {
    public typealias StreamFactory = @Sendable (_ remotePath: String, _ initialLines: Int) -> AsyncThrowingStream<String, Error>

    @Published public private(set) var lines: [RemoteLogLine] = []
    @Published public private(set) var cachedFilteredLines: [RemoteLogLine] = []
    @Published public private(set) var state: RemoteLogTailState = .idle
    @Published public var isAutoScrollEnabled: Bool = true
    @Published public private(set) var isPaused: Bool = false
    @Published public var filterQuery: String = "" {
        didSet { handleFilterCriteriaChanged() }
    }
    @Published public var isRegexFilter: Bool = false {
        didSet { handleFilterCriteriaChanged() }
    }
    @Published public var wrapLines: Bool = false
    @Published public private(set) var droppedLineCount: Int = 0
    @Published public private(set) var pendingPausedCount: Int = 0
    @Published public private(set) var regexError: String? = nil

    public let remotePath: String
    public let initialLines: Int
    public let maxLines: Int
    public let filterDebounceNanoseconds: UInt64

    /// Instrumentation counters for verifying incremental vs full-pass filtering behavior.
    public private(set) var fullFilterRebuildCount: Int = 0
    public private(set) var incrementalFilteredLineCount: Int = 0

    private let session: SSHSessionProtocol?
    private let streamFactory: StreamFactory?
    private var nextLineID: Int = 1
    private var pausedBuffer: [RemoteLogLine] = []
    private var streamTask: Task<Void, Never>?
    private var filterDebounceTask: Task<Void, Never>?
    private var filterRebuildTask: Task<Void, Never>?
    private var filterGeneration: UInt64 = 0
    private var isFilterCacheDirty: Bool = false
    private var compiledRegex: NSRegularExpression?

    public init(
        remotePath: String,
        session: SSHSessionProtocol? = nil,
        initialLines: Int = 500,
        maxLines: Int = 10_000,
        filterDebounceNanoseconds: UInt64 = 120_000_000,
        streamFactory: StreamFactory? = nil
    ) {
        self.remotePath = remotePath
        self.session = session
        self.initialLines = max(1, initialLines)
        self.maxLines = max(1, maxLines)
        self.filterDebounceNanoseconds = filterDebounceNanoseconds
        self.streamFactory = streamFactory
    }

    deinit {
        streamTask?.cancel()
        filterDebounceTask?.cancel()
        filterRebuildTask?.cancel()
    }

    // MARK: - Pure Helpers

    /// Builds a shell-safe `tail -n <N> -F -- <quotedPath>` command.
    nonisolated public static func buildTailCommand(remotePath: String, initialLines: Int = 500) -> String? {
        let trimmed = remotePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("\0"),
              !trimmed.split(separator: "/").contains("..") else {
            return nil
        }
        let lineCount = max(1, initialLines)
        let quoted = SFTPRemoteOperations.shellQuotedRemotePath(trimmed)
        return "tail -n \(lineCount) -F -- \(quoted)"
    }

    /// Strips ANSI CSI/OSC escape sequences and trailing carriage returns from a streamed log line.
    nonisolated public static func cleanLogLine(_ rawLine: String) -> String {
        let stripped = SessionLogger.stripANSI(from: rawLine)
        return stripped.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
    }

    // MARK: - Filtering & Export

    /// Returns cached filtered lines in O(1) without re-running regex across all buffered lines on redraw.
    public var filteredLines: [RemoteLogLine] {
        let trimmed = filterQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return lines }
        return cachedFilteredLines
    }

    public var filteredOutputText: String {
        filteredLines.map(\.text).joined(separator: "\n")
    }

    /// Forces immediate synchronous completion of any pending debounced filter rebuild.
    public func rebuildFilterCacheNow() {
        filterDebounceTask?.cancel()
        filterDebounceTask = nil
        filterRebuildTask?.cancel()
        filterRebuildTask = nil
        filterGeneration &+= 1
        recomputeFilterRegex()
        rebuildCacheSynchronously()
    }

    private func handleFilterCriteriaChanged() {
        recomputeFilterRegex()
        filterGeneration &+= 1
        let generation = filterGeneration
        filterDebounceTask?.cancel()
        filterDebounceTask = nil
        filterRebuildTask?.cancel()
        filterRebuildTask = nil

        let trimmed = filterQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            isFilterCacheDirty = false
            cachedFilteredLines.removeAll(keepingCapacity: false)
            return
        }
        if isRegexFilter && compiledRegex == nil {
            isFilterCacheDirty = false
            cachedFilteredLines.removeAll(keepingCapacity: false)
            return
        }

        if lines.count <= 500 || filterDebounceNanoseconds == 0 {
            rebuildCacheSynchronously()
            return
        }

        isFilterCacheDirty = true
        let debounceNs = filterDebounceNanoseconds
        filterDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: debounceNs)
            guard let self, !Task.isCancelled, self.filterGeneration == generation else { return }
            self.triggerFilterRebuild(forGeneration: generation)
        }
    }

    private func rebuildCacheSynchronously() {
        let trimmed = filterQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            cachedFilteredLines.removeAll(keepingCapacity: false)
            isFilterCacheDirty = false
            return
        }
        if isRegexFilter && compiledRegex == nil {
            cachedFilteredLines.removeAll(keepingCapacity: false)
            isFilterCacheDirty = false
            return
        }
        cachedFilteredLines = Self.filterEntries(
            lines,
            trimmedQuery: trimmed,
            isRegex: isRegexFilter,
            regex: compiledRegex
        )
        isFilterCacheDirty = false
        fullFilterRebuildCount += 1
    }

    private func triggerFilterRebuild(forGeneration generation: UInt64) {
        let trimmed = filterQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            cachedFilteredLines.removeAll(keepingCapacity: false)
            isFilterCacheDirty = false
            return
        }
        if isRegexFilter && compiledRegex == nil {
            cachedFilteredLines.removeAll(keepingCapacity: false)
            isFilterCacheDirty = false
            return
        }

        if lines.count <= 2000 {
            rebuildCacheSynchronously()
            return
        }

        let snapshot = lines
        let regex = compiledRegex
        let isRegex = isRegexFilter
        let lastSnapshotID = snapshot.last?.id ?? 0

        filterRebuildTask = Task.detached(priority: .userInitiated) { [weak self] in
            let matched = Self.filterEntries(
                snapshot,
                trimmedQuery: trimmed,
                isRegex: isRegex,
                regex: regex
            )
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.filterGeneration == generation else { return }
                var merged = matched
                if let minKeptID = self.lines.first?.id,
                   let firstKeepIdx = merged.firstIndex(where: { $0.id >= minKeptID }) {
                    if firstKeepIdx > 0 {
                        merged.removeFirst(firstKeepIdx)
                    }
                } else if self.lines.isEmpty {
                    merged.removeAll(keepingCapacity: false)
                } else if let minKeptID = self.lines.first?.id, (merged.last?.id ?? -1) < minKeptID {
                    merged.removeAll(keepingCapacity: false)
                }

                if let newestID = self.lines.last?.id, newestID > lastSnapshotID {
                    let deltaStart = self.lines.firstIndex(where: { $0.id > lastSnapshotID }) ?? self.lines.endIndex
                    let delta = self.lines[deltaStart...]
                    if !delta.isEmpty {
                        self.incrementalFilteredLineCount += delta.count
                        let deltaMatches = Self.filterEntries(
                            delta,
                            trimmedQuery: trimmed,
                            isRegex: isRegex,
                            regex: regex
                        )
                        merged.append(contentsOf: deltaMatches)
                    }
                }
                self.cachedFilteredLines = merged
                self.isFilterCacheDirty = false
                self.fullFilterRebuildCount += 1
            }
        }
    }

    nonisolated private static func filterEntries<S: Sequence>(
        _ entries: S,
        trimmedQuery: String,
        isRegex: Bool,
        regex: NSRegularExpression?
    ) -> [RemoteLogLine] where S.Element == RemoteLogLine {
        if isRegex {
            guard let regex else { return [] }
            return entries.filter { line in
                let range = NSRange(location: 0, length: (line.text as NSString).length)
                return regex.firstMatch(in: line.text, options: [], range: range) != nil
            }
        } else {
            return entries.filter { $0.text.localizedCaseInsensitiveContains(trimmedQuery) }
        }
    }

    private func recomputeFilterRegex() {
        let trimmed = filterQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isRegexFilter, !trimmed.isEmpty else {
            compiledRegex = nil
            regexError = nil
            return
        }
        do {
            compiledRegex = try NSRegularExpression(pattern: trimmed, options: [.caseInsensitive])
            regexError = nil
        } catch {
            compiledRegex = nil
            regexError = error.localizedDescription
        }
    }

    // MARK: - Stream Lifecycle

    public func start() {
        stop(resetState: false)
        state = .connecting

        let factory: StreamFactory
        if let streamFactory {
            factory = streamFactory
        } else if let session {
            factory = { path, count in
                Self.makeSessionStream(session: session, remotePath: path, initialLines: count)
            }
        } else {
            state = .failed("未提供可用的 SSH 会话")
            return
        }

        let targetPath = remotePath
        let count = initialLines
        let stream = factory(targetPath, count)

        streamTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.state = self.isPaused ? .paused : .streaming
            do {
                for try await rawChunk in stream {
                    if Task.isCancelled { break }
                    let sublines = rawChunk
                        .replacingOccurrences(of: "\r\n", with: "\n")
                        .replacingOccurrences(of: "\r", with: "\n")
                        .components(separatedBy: "\n")
                    self.appendLines(sublines, skipTrailingEmptyFromSplit: rawChunk.hasSuffix("\n"))
                }
                if !Task.isCancelled && self.state.isActive {
                    self.state = .stopped
                }
            } catch is CancellationError {
                if self.state != .stopped {
                    self.state = .stopped
                }
            } catch {
                if Task.isCancelled {
                    self.state = .stopped
                } else {
                    self.state = .failed(error.localizedDescription)
                }
            }
        }
    }

    public func stop() {
        stop(resetState: true)
    }

    private func stop(resetState: Bool) {
        streamTask?.cancel()
        streamTask = nil
        filterDebounceTask?.cancel()
        filterDebounceTask = nil
        filterRebuildTask?.cancel()
        filterRebuildTask = nil
        isPaused = false
        pausedBuffer.removeAll()
        pendingPausedCount = 0
        if resetState {
            state = .stopped
        }
    }

    public func pause() {
        guard !isPaused else { return }
        isPaused = true
        if state == .streaming {
            state = .paused
        }
    }

    public func resume() {
        guard isPaused else { return }
        isPaused = false
        if !pausedBuffer.isEmpty {
            appendEntriesToRingBuffer(pausedBuffer)
            pausedBuffer.removeAll()
            pendingPausedCount = 0
        }
        if state == .paused {
            state = .streaming
        }
    }

    public func togglePause() {
        if isPaused {
            resume()
        } else {
            pause()
        }
    }

    public func clear() {
        lines.removeAll()
        cachedFilteredLines.removeAll()
        pausedBuffer.removeAll()
        pendingPausedCount = 0
        droppedLineCount = 0
        isFilterCacheDirty = false
    }

    // MARK: - Line Ingestion & Ring Buffer

    public func appendLine(_ rawLine: String) {
        let cleaned = Self.cleanLogLine(rawLine)
        let entry = RemoteLogLine(id: nextLineID, text: cleaned)
        nextLineID += 1
        ingest([entry])
    }

    private func appendLines(_ rawLines: [String], skipTrailingEmptyFromSplit: Bool) {
        let count = skipTrailingEmptyFromSplit ? max(0, rawLines.count - 1) : rawLines.count
        guard count > 0 else { return }
        var entries: [RemoteLogLine] = []
        entries.reserveCapacity(count)
        for idx in 0..<count {
            let cleaned = Self.cleanLogLine(rawLines[idx])
            entries.append(RemoteLogLine(id: nextLineID, text: cleaned))
            nextLineID += 1
        }
        ingest(entries)
    }

    private func ingest(_ entries: [RemoteLogLine]) {
        guard !entries.isEmpty else { return }
        if isPaused {
            pausedBuffer.append(contentsOf: entries)
            if pausedBuffer.count > maxLines {
                let overflow = pausedBuffer.count - maxLines
                pausedBuffer.removeFirst(overflow)
                droppedLineCount += overflow
            }
            pendingPausedCount = pausedBuffer.count
        } else {
            appendEntriesToRingBuffer(entries)
        }
    }

    private func appendEntriesToRingBuffer(_ entries: [RemoteLogLine]) {
        lines.append(contentsOf: entries)
        var evicted = false
        if lines.count > maxLines {
            let overflow = lines.count - maxLines
            lines.removeFirst(overflow)
            droppedLineCount += overflow
            evicted = true
        }

        let trimmed = filterQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isFilterCacheDirty else { return }
        if isRegexFilter && compiledRegex == nil { return }

        if evicted {
            if let minKeptID = lines.first?.id {
                if let firstKeepIdx = cachedFilteredLines.firstIndex(where: { $0.id >= minKeptID }) {
                    if firstKeepIdx > 0 {
                        cachedFilteredLines.removeFirst(firstKeepIdx)
                    }
                } else {
                    cachedFilteredLines.removeAll(keepingCapacity: true)
                }
            } else {
                cachedFilteredLines.removeAll(keepingCapacity: true)
            }
        }

        incrementalFilteredLineCount += entries.count
        let newlyMatched = Self.filterEntries(
            entries,
            trimmedQuery: trimmed,
            isRegex: isRegexFilter,
            regex: compiledRegex
        )
        if !newlyMatched.isEmpty {
            cachedFilteredLines.append(contentsOf: newlyMatched)
        }
    }

    // MARK: - SSH / Local / Mock Stream Runners

    nonisolated private static func makeSessionStream(
        session: SSHSessionProtocol,
        remotePath: String,
        initialLines: Int
    ) -> AsyncThrowingStream<String, Error> {
        guard let tailCommand = buildTailCommand(remotePath: remotePath, initialLines: initialLines) else {
            return AsyncThrowingStream { continuation in
                continuation.finish(throwing: NSError(
                    domain: "ApexSSH.RemoteLogTail",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "无效的远程日志路径"]
                ))
            }
        }

        if let nativeSession = session as? NativeSSHSession {
            return makeNativeSSHStream(nativeSession: nativeSession, tailCommand: tailCommand)
        }

        if session is LocalTerminalSession {
            return makeLocalTailStream(remotePath: remotePath, initialLines: initialLines)
        }

        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let output = try await session.executeCommand(tailCommand)
                    if !output.isEmpty {
                        continuation.yield(output)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    nonisolated private static func makeLocalTailStream(
        remotePath: String,
        initialLines: Int
    ) -> AsyncThrowingStream<String, Error> {
        let expandedPath = LocalTerminalSession.expandPath(remotePath)
        return makeProcessLineStream(
            executableURL: URL(fileURLWithPath: "/usr/bin/tail"),
            arguments: ["-n", "\(max(1, initialLines))", "-F", "--", expandedPath],
            grants: nil,
            accesses: []
        )
    }

    /// Builds SSH argv for remote `tail -F` streaming, allocating a remote PTY (`-tt`)
    /// so closing local `ssh` delivers SIGHUP immediately even on quiet logs.
    nonisolated static func buildSSHStreamArguments(
        session: Session,
        authArgs: [String],
        jumpArgs: [String],
        controlArgs: [String],
        tailCommand: String,
        includeBatchMode: Bool
    ) -> [String] {
        let host = strippedDestinationHost(session.host)
        let target = "\(session.username)@\(host)"
        var args: [String] = []
        if includeBatchMode {
            args.append(contentsOf: ["-o", "BatchMode=yes"])
        }
        args.append(contentsOf: [
            "-tt",
            "-o", "StrictHostKeyChecking=accept-new",
            "-o", "ConnectTimeout=10",
        ])
        args.append(contentsOf: authArgs)
        args.append(contentsOf: jumpArgs)
        args.append(contentsOf: controlArgs)
        args.append(contentsOf: [
            "-p", "\(session.port)",
            "--",
            target,
            tailCommand
        ])
        return args
    }

    nonisolated private static func makeNativeSSHStream(
        nativeSession: NativeSSHSession,
        tailCommand: String
    ) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            struct StreamLifecycle {
                var cancelled: Bool = false
                var process: Process? = nil
            }
            let lifecycleBox = OSAllocatedUnfairLock(initialState: StreamLifecycle())
            let grantsBox = OSAllocatedUnfairLock<ChildProcessFileGrants?>(initialState: nil)
            let accessesBox = OSAllocatedUnfairLock<[FileAccessLease]>(initialState: [])

            let task = Task.detached(priority: .userInitiated) {
                var keyAccess: FileAccessLease?
                var certAccess: FileAccessLease?
                defer {
                    keyAccess?.close()
                    certAccess?.close()
                }
                do {
                    try NativeSSHSession.validateDestination(
                        username: nativeSession.session.username,
                        host: nativeSession.session.host
                    )
                    let resolvedSecret = await SSHTunnelManager.resolveSecret(for: nativeSession.session)
                    keyAccess = try nativeSession.acquirePrivateKeyAccess()
                    certAccess = try nativeSession.acquireCertificateAccess()
                    let keyURL = keyAccess?.url
                    let certURL = certAccess?.url
                    let leases = [keyAccess, certAccess].compactMap { $0 }
                    accessesBox.withLock { $0 = leases }
                    keyAccess = nil
                    certAccess = nil

                    let authArgs = nativeSession.sshAuthArgs(
                        privateKeyURL: keyURL,
                        certificateURL: certURL
                    )
                    let jumpArgs = nativeSession.advancedConnectionArgs(channel: .nonInteractiveSSH)
                    let ctrlArgs = nativeSession.controlMasterArguments
                    let channel = DistributionChannel.current

                    var binaryPath = "/usr/bin/ssh"
                    var args: [String]
                    var processEnv: [String: String]?
                    let hasStoreAuth = channel == .appStore && !(resolvedSecret?.isEmpty ?? true)
                    if let secret = resolvedSecret, !secret.isEmpty,
                       let passBin = nativeSession.sshpassExecutablePath {
                        binaryPath = passBin
                        let sshArgs = buildSSHStreamArguments(
                            session: nativeSession.session,
                            authArgs: authArgs,
                            jumpArgs: jumpArgs,
                            controlArgs: ctrlArgs,
                            tailCommand: tailCommand,
                            includeBatchMode: false
                        )
                        args = nativeSession.sshpassEnvArguments(tool: "/usr/bin/ssh") + sshArgs
                        processEnv = NativeSSHSession.processEnvironment(withSSHPass: secret)
                    } else {
                        args = buildSSHStreamArguments(
                            session: nativeSession.session,
                            authArgs: authArgs,
                            jumpArgs: jumpArgs,
                            controlArgs: ctrlArgs,
                            tailCommand: tailCommand,
                            includeBatchMode: !hasStoreAuth
                        )
                    }

                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: binaryPath)
                    process.arguments = args
                    if let processEnv {
                        process.environment = processEnv
                    }
                    process.standardInput = FileHandle.nullDevice

                    if channel == .appStore,
                       let prepared = try nativeSession.prepareStoreCommand(
                           binaryPath: binaryPath,
                           arguments: args,
                           accesses: leases,
                           authenticationSecret: resolvedSecret
                       ) {
                        process.executableURL = URL(fileURLWithPath: prepared.binaryPath)
                        process.arguments = prepared.arguments
                        var env = ProcessInfo.processInfo.environment
                        env[ChildProcessFileGrants.environmentKey] = prepared.grants.fileURL.path
                        process.environment = env
                        grantsBox.withLock { $0 = prepared.grants }
                    }

                    let stdoutPipe = Pipe()
                    let stderrPipe = Pipe()
                    process.standardOutput = stdoutPipe
                    process.standardError = stderrPipe

                    let shouldRun = lifecycleBox.withLock { state -> Bool in
                        if state.cancelled || Task.isCancelled { return false }
                        state.process = process
                        return true
                    }
                    guard shouldRun else {
                        grantsBox.withLock { $0?.close(); $0 = nil }
                        accessesBox.withLock { $0.forEach { $0.close() }; $0.removeAll() }
                        continuation.finish()
                        return
                    }

                    try await streamProcessPipes(
                        process: process,
                        stdoutPipe: stdoutPipe,
                        stderrPipe: stderrPipe,
                        isCancelled: { lifecycleBox.withLock { $0.cancelled } || Task.isCancelled },
                        continuation: continuation
                    )
                } catch {
                    continuation.finish(throwing: error)
                }
                grantsBox.withLock { $0?.close(); $0 = nil }
                accessesBox.withLock { $0.forEach { $0.close() }; $0.removeAll() }
            }

            continuation.onTermination = { _ in
                task.cancel()
                let procToStop: Process? = lifecycleBox.withLock { state in
                    state.cancelled = true
                    return state.process
                }
                if let process = procToStop {
                    DispatchQueue.global(qos: .utility).async {
                        terminateProcessTree(process)
                    }
                }
                grantsBox.withLock { $0?.close(); $0 = nil }
                accessesBox.withLock { $0.forEach { $0.close() }; $0.removeAll() }
            }
        }
    }

    nonisolated private static func makeProcessLineStream(
        executableURL: URL,
        arguments: [String],
        grants: ChildProcessFileGrants?,
        accesses: [FileAccessLease]
    ) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            struct StreamLifecycle {
                var cancelled: Bool = false
                var process: Process? = nil
            }
            let process = Process()
            process.executableURL = executableURL
            process.arguments = arguments
            process.standardInput = FileHandle.nullDevice
            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe
            let lifecycleBox = OSAllocatedUnfairLock(initialState: StreamLifecycle(cancelled: false, process: process))

            let task = Task.detached(priority: .userInitiated) {
                defer {
                    grants?.close()
                    accesses.forEach { $0.close() }
                }
                let canStart = lifecycleBox.withLock { !$0.cancelled && !Task.isCancelled }
                guard canStart else {
                    continuation.finish()
                    return
                }
                do {
                    try await streamProcessPipes(
                        process: process,
                        stdoutPipe: stdoutPipe,
                        stderrPipe: stderrPipe,
                        isCancelled: { lifecycleBox.withLock { $0.cancelled } || Task.isCancelled },
                        continuation: continuation
                    )
                } catch {
                    continuation.finish(throwing: error)
                }
            }

            continuation.onTermination = { _ in
                task.cancel()
                lifecycleBox.withLock { $0.cancelled = true }
                DispatchQueue.global(qos: .utility).async {
                    terminateProcessTree(process)
                }
                grants?.close()
                accesses.forEach { $0.close() }
            }
        }
    }

    private final class PipeLineAccumulator: @unchecked Sendable {
        private let lock = NSLock()
        private var utf8Decoder = UTF8StreamDecoder()
        private var pendingLineBuffer = ""

        func appendChunk(_ chunk: Data) -> String? {
            lock.withLock {
                let decoded = utf8Decoder.decode(chunk)
                pendingLineBuffer.append(decoded)
                if let lastNL = pendingLineBuffer.lastIndex(of: "\n") {
                    let upToNL = String(pendingLineBuffer[...lastNL])
                    pendingLineBuffer = String(pendingLineBuffer[pendingLineBuffer.index(after: lastNL)...])
                    return upToNL
                }
                if pendingLineBuffer.count > 16_384 {
                    let flush = pendingLineBuffer
                    pendingLineBuffer = ""
                    return flush
                }
                return nil
            }
        }

        func finish() -> String {
            lock.withLock {
                let rem = utf8Decoder.finish()
                pendingLineBuffer.append(rem)
                let out = pendingLineBuffer
                pendingLineBuffer = ""
                return out
            }
        }
    }

    /// Exposed for testing: streams stdout/stderr lines of an arbitrary local process, draining both
    /// pipes to EOF via `DispatchGroup` before completing.
    nonisolated static func makeProcessLineStreamForTesting(
        executableURL: URL,
        arguments: [String]
    ) -> AsyncThrowingStream<String, Error> {
        makeProcessLineStream(
            executableURL: executableURL,
            arguments: arguments,
            grants: nil,
            accesses: []
        )
    }

    nonisolated private static func streamProcessPipes(
        process: Process,
        stdoutPipe: Pipe,
        stderrPipe: Pipe,
        isCancelled: @escaping @Sendable () -> Bool,
        continuation: AsyncThrowingStream<String, Error>.Continuation
    ) async throws {
        let stderrTail = OSAllocatedUnfairLock(initialState: Data())
        let accumulator = PipeLineAccumulator()
        let ioQueue = DispatchQueue(label: "com.apexterm.remote-log-tail.io", qos: .userInitiated)
        let drainGroup = DispatchGroup()

        let stdoutFD = stdoutPipe.fileHandleForReading.fileDescriptor
        let stderrFD = stderrPipe.fileHandleForReading.fileDescriptor
        let stdoutFlags = fcntl(stdoutFD, F_GETFL, 0)
        if stdoutFlags >= 0 { _ = fcntl(stdoutFD, F_SETFL, stdoutFlags | O_NONBLOCK) }
        let stderrFlags = fcntl(stderrFD, F_GETFL, 0)
        if stderrFlags >= 0 { _ = fcntl(stderrFD, F_SETFL, stderrFlags | O_NONBLOCK) }

        let stdoutSource = DispatchSource.makeReadSource(fileDescriptor: stdoutFD, queue: ioQueue)
        let stderrSource = DispatchSource.makeReadSource(fileDescriptor: stderrFD, queue: ioQueue)

        drainGroup.enter()
        var readBuffer = [UInt8](repeating: 0, count: 16_384)
        stdoutSource.setEventHandler {
            while true {
                let n = read(stdoutFD, &readBuffer, readBuffer.count)
                if n > 0 {
                    let chunk = Data(readBuffer[0..<n])
                    if let readyLines = accumulator.appendChunk(chunk), !readyLines.isEmpty {
                        continuation.yield(readyLines)
                    }
                } else if n == 0 {
                    if !stdoutSource.isCancelled { stdoutSource.cancel() }
                    break
                } else {
                    let err = errno
                    if err == EINTR { continue }
                    if err == EAGAIN || err == EWOULDBLOCK { break }
                    if !stdoutSource.isCancelled { stdoutSource.cancel() }
                    break
                }
            }
        }
        stdoutSource.setCancelHandler {
            let trailing = accumulator.finish()
            if !trailing.isEmpty {
                continuation.yield(trailing)
            }
            try? stdoutPipe.fileHandleForReading.close()
            drainGroup.leave()
        }

        drainGroup.enter()
        var errBuffer = [UInt8](repeating: 0, count: 4096)
        stderrSource.setEventHandler {
            while true {
                let n = read(stderrFD, &errBuffer, errBuffer.count)
                if n > 0 {
                    let chunk = Data(errBuffer[0..<n])
                    stderrTail.withLock { buf in
                        buf.append(chunk)
                        if buf.count > 16_384 {
                            buf = Data(buf.suffix(16_384))
                        }
                    }
                } else if n == 0 {
                    if !stderrSource.isCancelled { stderrSource.cancel() }
                    break
                } else {
                    let err = errno
                    if err == EINTR { continue }
                    if err == EAGAIN || err == EWOULDBLOCK { break }
                    if !stderrSource.isCancelled { stderrSource.cancel() }
                    break
                }
            }
        }
        stderrSource.setCancelHandler {
            try? stderrPipe.fileHandleForReading.close()
            drainGroup.leave()
        }

        stdoutSource.resume()
        stderrSource.resume()

        let exitStatus: Int32
        do {
            exitStatus = try await withCheckedThrowingContinuation { (exitCont: CheckedContinuation<Int32, Error>) in
                let resumed = OSAllocatedUnfairLock(initialState: false)
                process.terminationHandler = { proc in
                    let shouldResume = resumed.withLock { flag -> Bool in
                        if flag { return false }
                        flag = true
                        return true
                    }
                    if shouldResume {
                        exitCont.resume(returning: proc.terminationStatus)
                    }
                }
                do {
                    if isCancelled() {
                        throw CancellationError()
                    }
                    try process.run()
                    try? stdoutPipe.fileHandleForWriting.close()
                    try? stderrPipe.fileHandleForWriting.close()
                    if isCancelled() {
                        DispatchQueue.global(qos: .utility).async {
                            terminateProcessTree(process)
                        }
                    }
                } catch {
                    try? stdoutPipe.fileHandleForWriting.close()
                    try? stderrPipe.fileHandleForWriting.close()
                    let shouldResume = resumed.withLock { flag -> Bool in
                        if flag { return false }
                        flag = true
                        return true
                    }
                    if shouldResume {
                        exitCont.resume(throwing: error)
                    }
                }
            }
        } catch {
            ioQueue.async {
                if !stdoutSource.isCancelled { stdoutSource.cancel() }
                if !stderrSource.isCancelled { stderrSource.cancel() }
            }
            if isCancelled() || error is CancellationError {
                continuation.finish()
                return
            }
            throw error
        }

        // Wait for both stdout and stderr pipe sources to drain to EOF via DispatchGroup.
        // A bounded fallback timeout ensures a leaked grandchild FD cannot hang completion forever.
        await withCheckedContinuation { (drainCont: CheckedContinuation<Void, Never>) in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let timeoutItem = DispatchWorkItem {
                if !stdoutSource.isCancelled { stdoutSource.cancel() }
                if !stderrSource.isCancelled { stderrSource.cancel() }
            }
            ioQueue.asyncAfter(deadline: .now() + .milliseconds(750), execute: timeoutItem)
            drainGroup.notify(queue: ioQueue) {
                timeoutItem.cancel()
                let shouldResume = resumed.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                if shouldResume {
                    drainCont.resume()
                }
            }
        }

        if isCancelled() {
            continuation.finish()
            return
        }

        if exitStatus != 0 {
            let errText = stderrTail.withLock { String(decoding: $0, as: UTF8.self) }
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let msg = errText.isEmpty ? "远程日志追踪进程异常退出 (exit \(exitStatus))" : errText
            continuation.finish(throwing: NSError(
                domain: "ApexSSH.RemoteLogTail",
                code: Int(exitStatus),
                userInfo: [NSLocalizedDescriptionKey: msg]
            ))
        } else {
            continuation.finish()
        }
    }

    nonisolated private static func strippedDestinationHost(_ host: String) -> String {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") && trimmed.count >= 2 {
            return String(trimmed.dropFirst().dropLast())
        }
        return trimmed
    }

    nonisolated private static func descendantPIDs(of parent: pid_t) -> [pid_t] {
        var children = [pid_t](repeating: 0, count: 64)
        let count = proc_listchildpids(parent, &children, Int32(children.count * MemoryLayout<pid_t>.stride))
        guard count > 0 else { return [] }
        let direct = children.prefix(Int(count)).filter { $0 > 0 }
        return direct.flatMap { [$0] + descendantPIDs(of: $0) }
    }

    nonisolated private static func terminateProcessTree(_ process: Process) {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        if pid > 0 {
            for child in descendantPIDs(of: pid).reversed() {
                kill(child, SIGTERM)
            }
            kill(pid, SIGTERM)
            usleep(50_000)
            if process.isRunning {
                for child in descendantPIDs(of: pid).reversed() {
                    kill(child, SIGKILL)
                }
                kill(pid, SIGKILL)
            }
        }
    }
}
