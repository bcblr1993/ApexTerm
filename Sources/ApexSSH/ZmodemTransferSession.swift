import Foundation
import os
import ApexCore

// MARK: - Stream Trigger & Progress Models

public enum ZmodemDirection: String, Sendable, Equatable {
    /// Receiving files from remote `sz` to local disk.
    case receive
    /// Sending local files to remote `rz`.
    case send
}

public enum ZmodemTransferPhase: Sendable, Equatable {
    case idle
    case awaitingFiles
    case handshaking
    case transferring
    case completed
    case cancelled
    case failed(String)

    public var isTerminal: Bool {
        switch self {
        case .completed, .cancelled, .failed:
            return true
        case .idle, .awaitingFiles, .handshaking, .transferring:
            return false
        }
    }
}

public struct ZmodemCompletedFile: Sendable, Equatable {
    public let filename: String
    public let localURL: URL
    public let bytesTransferred: UInt64

    public init(filename: String, localURL: URL, bytesTransferred: UInt64) {
        self.filename = filename
        self.localURL = localURL
        self.bytesTransferred = bytesTransferred
    }
}

public struct ZmodemTransferProgress: Sendable, Equatable {
    public let direction: ZmodemDirection
    public let phase: ZmodemTransferPhase
    public let currentFileName: String?
    public let currentFileIndex: Int
    public let totalFiles: Int?
    public let bytesTransferred: UInt64
    public let totalBytes: UInt64?
    public let completedFiles: [ZmodemCompletedFile]
    public let bytesPerSecond: Double
    public let errorMessage: String?

    public init(
        direction: ZmodemDirection,
        phase: ZmodemTransferPhase,
        currentFileName: String? = nil,
        currentFileIndex: Int = 0,
        totalFiles: Int? = nil,
        bytesTransferred: UInt64 = 0,
        totalBytes: UInt64? = nil,
        completedFiles: [ZmodemCompletedFile] = [],
        bytesPerSecond: Double = 0,
        errorMessage: String? = nil
    ) {
        self.direction = direction
        self.phase = phase
        self.currentFileName = currentFileName
        self.currentFileIndex = currentFileIndex
        self.totalFiles = totalFiles
        self.bytesTransferred = bytesTransferred
        self.totalBytes = totalBytes
        self.completedFiles = completedFiles
        self.bytesPerSecond = bytesPerSecond
        self.errorMessage = errorMessage
    }

    public var fractionCompleted: Double {
        guard let totalBytes, totalBytes > 0 else {
            if case .completed = phase { return 1.0 }
            return 0.0
        }
        return min(1.0, max(0.0, Double(bytesTransferred) / Double(totalBytes)))
    }
}

// MARK: - Stream Detector

public enum ZmodemTriggerEvent: Sendable, Equatable {
    /// Remote `sz` sent ZRQINIT (`**\x18B00...`), requesting us to receive files.
    case receiveReady(ZmodemHeader)
    /// Remote `rz` sent ZRINIT (`**\x18B01...`), requesting us to send files.
    case sendRequested(ZmodemHeader)
    /// Remote sent 5x CAN (`0x18`) abort sequence.
    case cancelled
}

/// Scans an idle PTY byte stream for incoming ZMODEM `sz` (`ZRQINIT`) or `rz` (`ZRINIT`) headers
/// across arbitrary packet boundaries without corrupting normal terminal output.
public struct ZmodemStreamDetector: Sendable {
    public struct ScanResult: Sendable, Equatable {
        public let passthroughData: Data
        public let detectedTrigger: ZmodemTriggerEvent?
        public let remainingZmodemData: Data

        public init(
            passthroughData: Data,
            detectedTrigger: ZmodemTriggerEvent?,
            remainingZmodemData: Data
        ) {
            self.passthroughData = passthroughData
            self.detectedTrigger = detectedTrigger
            self.remainingZmodemData = remainingZmodemData
        }
    }

    private var pending = Data()
    private let maxHoldBytes = 64

    public init() {}

    public var hasPendingBytes: Bool { !pending.isEmpty }

    public mutating func reset() {
        pending.removeAll(keepingCapacity: false)
    }

    /// Flushes any held ambiguous trailing bytes (e.g., an isolated `*` or `r`) to terminal passthrough.
    public mutating func flushIdlePending() -> Data {
        guard !pending.isEmpty else { return Data() }
        let out = pending
        pending.removeAll(keepingCapacity: false)
        return out
    }

    /// Consumes a chunk of PTY output, returning non-ZMODEM bytes and any detected ZMODEM trigger.
    public mutating func consume(_ data: Data) -> ScanResult {
        guard !data.isEmpty else {
            return ScanResult(passthroughData: Data(), detectedTrigger: nil, remainingZmodemData: Data())
        }

        pending.append(data)
        let bytes = Array(pending)
        var passthrough = Data()
        var index = 0

        while index < bytes.count {
            // 1. Check for 5x CAN (0x18) abort sequence.
            if bytes[index] == ZmodemConstants.zdle {
                var canCount = 1
                while index + canCount < bytes.count && bytes[index + canCount] == ZmodemConstants.zdle {
                    canCount += 1
                }
                if canCount >= 5 {
                    var consumeEnd = index + canCount
                    var bsCount = 0
                    while consumeEnd < bytes.count && bsCount < 5 && bytes[consumeEnd] == ZmodemConstants.bs {
                        consumeEnd += 1
                        bsCount += 1
                    }
                    let remaining = Data(bytes[consumeEnd...])
                    pending.removeAll(keepingCapacity: false)
                    return ScanResult(
                        passthroughData: passthrough,
                        detectedTrigger: .cancelled,
                        remainingZmodemData: remaining
                    )
                } else if index + canCount == bytes.count {
                    // Partial CAN sequence at end of chunk; hold it.
                    pending = Data(bytes[index...])
                    return ScanResult(passthroughData: passthrough, detectedTrigger: nil, remainingZmodemData: Data())
                }
            }

            // 2. Hold trailing `rz\r` / `rz\r\n` prefix if it reaches the end of the current chunk.
            if bytes[index] == 0x72 { // 'r'
                let tail = bytes[index...]
                if Self.isPartialRZBanner(tail) {
                    pending = Data(tail)
                    return ScanResult(passthroughData: passthrough, detectedTrigger: nil, remainingZmodemData: Data())
                }
            }

            // 3. Check for ZPAD ('*') header start (linear-time run-skipping to avoid O(N^3) on '*' banners).
            if bytes[index] == ZmodemConstants.zpad {
                var runEnd = index + 1
                while runEnd < bytes.count && bytes[runEnd] == ZmodemConstants.zpad {
                    runEnd += 1
                }
                if runEnd == bytes.count {
                    // Trailing '*' run at end of chunk: only hold at most 2 ZPADs for cross-packet framing.
                    let holdCount = min(2, runEnd - index)
                    let flushEnd = runEnd - holdCount
                    if flushEnd > index {
                        passthrough.append(contentsOf: bytes[index..<flushEnd])
                    }
                    let holdFrom = Self.rzBannerStartIndex(in: passthrough)
                    let heldBanner = passthrough[holdFrom...]
                    passthrough = passthrough[..<holdFrom]
                    var held = Data(heldBanner)
                    held.append(contentsOf: bytes[flushEnd..<runEnd])
                    pending = held
                    return ScanResult(passthroughData: passthrough, detectedTrigger: nil, remainingZmodemData: Data())
                }
                if bytes[runEnd] != ZmodemConstants.zdle {
                    // Ordinary '*' run (e.g. CLI banner or SQL border) not followed by ZDLE: pass through in O(1).
                    passthrough.append(contentsOf: bytes[index..<runEnd])
                    index = runEnd
                    continue
                }

                // Only the last 1-2 ZPADs before ZDLE can start a valid ZMODEM header.
                let probeStart = max(index, runEnd - 2)
                if probeStart > index {
                    passthrough.append(contentsOf: bytes[index..<probeStart])
                }

                var probe = ZmodemFrameDecoder()
                var probeOffset = probeStart
                var matchedHeader: ZmodemHeader?
                var failedProbe = false
                var incompleteAtEnd = true

                while probeOffset < bytes.count {
                    let single = Data([bytes[probeOffset]])
                    let events = probe.consume(single)
                    probeOffset += 1

                    if let event = events.first {
                        switch event {
                        case .header(let header):
                            matchedHeader = header
                            incompleteAtEnd = false
                        case .error, .cancel, .overAndOut, .dataSubpacket:
                            failedProbe = true
                            incompleteAtEnd = false
                        }
                        break
                    }

                    // If decoder returned to idle without emitting a header, this sequence was ordinary text.
                    if !Self.decoderLooksActive(slice: Array(bytes[probeStart..<probeOffset])) {
                        failedProbe = true
                        incompleteAtEnd = false
                        break
                    }
                }

                if let header = matchedHeader, header.type == .zrqinit || header.type == .zrinit {
                    passthrough = Self.stripTrailingRZBanner(from: passthrough)
                    let trigger: ZmodemTriggerEvent = header.type == .zrqinit
                        ? .receiveReady(header)
                        : .sendRequested(header)
                    let remaining = Data(bytes[probeStart...])
                    pending.removeAll(keepingCapacity: false)
                    return ScanResult(
                        passthroughData: passthrough,
                        detectedTrigger: trigger,
                        remainingZmodemData: remaining
                    )
                }

                if incompleteAtEnd && !failedProbe && (bytes.count - probeStart) <= maxHoldBytes {
                    let holdFrom = Self.rzBannerStartIndex(in: passthrough)
                    let heldBanner = passthrough[holdFrom...]
                    passthrough = passthrough[..<holdFrom]
                    var held = Data(heldBanner)
                    held.append(contentsOf: bytes[probeStart...])
                    pending = held
                    return ScanResult(passthroughData: passthrough, detectedTrigger: nil, remainingZmodemData: Data())
                }

                passthrough.append(contentsOf: bytes[probeStart..<runEnd])
                index = runEnd
                continue
            }

            passthrough.append(bytes[index])
            index += 1
        }

        pending.removeAll(keepingCapacity: false)
        return ScanResult(passthroughData: passthrough, detectedTrigger: nil, remainingZmodemData: Data())
    }

    private static func isPartialRZBanner(_ tail: ArraySlice<UInt8>) -> Bool {
        let candidates: [[UInt8]] = [
            [0x72],                   // "r"
            [0x72, 0x7A],             // "rz"
            [0x72, 0x7A, 0x0D],       // "rz\r"
            [0x72, 0x7A, 0x0D, 0x0A]  // "rz\r\n"
        ]
        for candidate in candidates where Array(tail) == candidate {
            return true
        }
        return false
    }

    private static func rzBannerStartIndex(in data: Data) -> Data.Index {
        let suffixes: [[UInt8]] = [
            [0x72, 0x7A, 0x0D, 0x0A],
            [0x72, 0x7A, 0x0D]
        ]
        for suffix in suffixes where data.count >= suffix.count {
            let start = data.index(data.endIndex, offsetBy: -suffix.count)
            if Array(data[start...]) == suffix {
                return start
            }
        }
        return data.endIndex
    }

    private static func stripTrailingRZBanner(from data: Data) -> Data {
        let start = rzBannerStartIndex(in: data)
        return Data(data[..<start])
    }

    /// Lightweight prefix check for whether a slice beginning with ZPAD can still become a valid ZMODEM header.
    private static func decoderLooksActive(slice: [UInt8]) -> Bool {
        guard !slice.isEmpty, slice[0] == ZmodemConstants.zpad else { return false }
        var idx = 1
        while idx < slice.count && slice[idx] == ZmodemConstants.zpad {
            idx += 1
        }
        if idx == slice.count { return true }
        guard slice[idx] == ZmodemConstants.zdle else { return false }
        idx += 1
        if idx == slice.count { return true }
        switch slice[idx] {
        case ZmodemConstants.zhex, ZmodemConstants.zbin, ZmodemConstants.zbin32:
            return true
        default:
            return false
        }
    }
}

// MARK: - Transfer Session Coordinator

/// Coordinates ZMODEM send/receive transfers over an SSH/PTY byte stream.
/// Safe to wire directly into `NativeSSHSession` (`setOutputHandler` / `sendInputSync`) and `WorkspaceView`.
public final class ZmodemTransferSession: @unchecked Sendable {
    private enum Mode {
        case idle
        case awaitingReceiveApproval(pendingData: Data)
        case awaitingFiles(remoteHeader: ZmodemHeader)
        case receiving(ReceiveContext)
        case sending(SendContext)
    }

    private enum TimeoutKind {
        case postZfin
        case inactivity
    }

    private struct ReceiveContext {
        enum SubpacketTarget {
            case zsinit
            case zfile
            case zdata(offsetMatches: Bool)
        }

        struct ActiveFile {
            let rawFilename: String
            let filename: String
            let destinationURL: URL
            let stagingURL: URL
            let fileHandle: FileHandle
            let expectedSize: UInt64?
            var bytesWritten: UInt64
            let useCRC32: Bool
        }

        var activeFile: ActiveFile?
        var completedFiles: [ZmodemCompletedFile] = []
        var totalBytesTransferred: UInt64 = 0
        var expectingSubpacketFor: SubpacketTarget?
        var consecutiveErrors: Int = 0
        var finSent: Bool = false
        let startedAt: Date = Date()
    }

    private struct SendContext {
        enum Phase {
            case waitingZRINIT
            case waitingZRPOS
            case waitingAck
            case waitingEOFConfirm
            case waitingZFIN
        }

        let files: [URL]
        var currentIndex: Int = 0
        var currentHandle: FileHandle?
        var currentFileSize: UInt64 = 0
        var currentFileName: String = ""
        var currentOffset: UInt64 = 0
        var windowStartOffset: UInt64 = 0
        var useCRC32: Bool
        var escapeControlChars: Bool = false
        var remoteBufferSize: UInt16
        var phase: Phase
        var completedFiles: [ZmodemCompletedFile] = []
        let totalBytesAllFiles: UInt64
        var totalBytesSentBeforeCurrent: UInt64 = 0
        var lastRequestedOffset: UInt64?
        var sameOffsetRetryCount: Int = 0
        var consecutiveErrors: Int = 0
        let startedAt: Date = Date()
    }

    private struct InternalState {
        var mode: Mode = .idle
        var detector = ZmodemStreamDetector()
        var decoder: ZmodemFrameDecoder
        var queuedSendFiles: [URL] = []
        var pendingCancelTailCAN: Int = 0
        var pendingCancelTailBS: Int = 0
        var lastProgress: ZmodemTransferProgress = ZmodemTransferProgress(
            direction: .receive,
            phase: .idle
        )
    }

    /// Tiny lock-free-friendly snapshot protected by `OSAllocatedUnfairLock` (never held across disk I/O or fsync).
    private struct SnapshotState {
        var isActive: Bool = false
        var hasPendingDetectorBytes: Bool = false
        var lastProgress: ZmodemTransferProgress = ZmodemTransferProgress(
            direction: .receive,
            phase: .idle
        )
        var generation: UInt64 = 0
        var cancelRequestedGeneration: UInt64? = nil
        var timeoutTimer: DispatchSourceTimer? = nil
    }

    public let downloadDirectory: URL
    public let securityPolicy: ZmodemSecurityPolicy
    public let chunkSize: Int
    public let preferCRC32: Bool
    public let postZfinTimeout: TimeInterval
    public let inactivityTimeout: TimeInterval

    private let onSendBytes: @Sendable (Data) -> Void
    private let onPassthroughBytes: (@Sendable (Data) -> Void)?
    private let onProgress: (@Sendable (ZmodemTransferProgress) -> Void)?
    private let onSendRequested: (@Sendable (ZmodemHeader) -> Void)?
    private let onReceiveRequested: (@Sendable () -> Void)?
    /// Fast-path snapshot lock for `@MainActor` queries (`isActive`, `currentProgress`, `hasPendingDetectorBytes`, `cancel()`).
    /// NEVER held across filesystem operations (`open`, `write`, `read`, `synchronize`, `rename`, `createDirectory`).
    private let snapshotLock: OSAllocatedUnfairLock<SnapshotState>
    /// Serializes protocol framing and disk I/O on the PTY/worker path independently of `snapshotLock`.
    private let ioLock = NSLock()
    private var protocolState: InternalState
    private let timerQueue = DispatchQueue(label: "com.apexterm.zmodem.timer", qos: .utility)

    private static let maxConsecutiveErrors = 10

    public init(
        downloadDirectory: URL,
        securityPolicy: ZmodemSecurityPolicy = .default,
        chunkSize: Int = 1024,
        preferCRC32: Bool = true,
        postZfinTimeout: TimeInterval = 2.0,
        inactivityTimeout: TimeInterval = 30.0,
        onSendBytes: @escaping @Sendable (Data) -> Void,
        onPassthroughBytes: (@Sendable (Data) -> Void)? = nil,
        onProgress: (@Sendable (ZmodemTransferProgress) -> Void)? = nil,
        onSendRequested: (@Sendable (ZmodemHeader) -> Void)? = nil,
        onReceiveRequested: (@Sendable () -> Void)? = nil
    ) {
        self.downloadDirectory = downloadDirectory
        self.securityPolicy = securityPolicy
        self.chunkSize = min(8192, max(256, chunkSize))
        self.preferCRC32 = preferCRC32
        self.postZfinTimeout = max(0.05, postZfinTimeout)
        self.inactivityTimeout = max(0.1, inactivityTimeout)
        self.onSendBytes = onSendBytes
        self.onPassthroughBytes = onPassthroughBytes
        self.onProgress = onProgress
        self.onSendRequested = onSendRequested
        self.onReceiveRequested = onReceiveRequested
        self.protocolState = InternalState(
            decoder: ZmodemFrameDecoder(maxSubpacketBytes: securityPolicy.maxSubpacketBytes)
        )
        self.snapshotLock = OSAllocatedUnfairLock(initialState: SnapshotState())
    }

    deinit {
        cancelTimeoutTimer()
        cleanupActiveHandlesAndStaging(&protocolState)
    }

    public var currentProgress: ZmodemTransferProgress {
        snapshotLock.withLock { $0.lastProgress }
    }

    public var isActive: Bool {
        snapshotLock.withLock { $0.isActive }
    }

    public var hasPendingDetectorBytes: Bool {
        snapshotLock.withLock { $0.hasPendingDetectorBytes }
    }

    private func syncSnapshotAndTimer(from s: InternalState, generation: UInt64) {
        let active: Bool
        let timeoutSpec: (TimeInterval, TimeoutKind)?
        switch s.mode {
        case .idle:
            active = false
            timeoutSpec = nil
        case .awaitingFiles, .awaitingReceiveApproval:
            active = true
            timeoutSpec = (inactivityTimeout, .inactivity)
        case .receiving(let ctx):
            active = true
            timeoutSpec = ctx.finSent ? (postZfinTimeout, .postZfin) : (inactivityTimeout, .inactivity)
        case .sending:
            active = true
            timeoutSpec = (inactivityTimeout, .inactivity)
        }

        let oldTimer = snapshotLock.withLock { snap -> DispatchSourceTimer? in
            let prev = snap.timeoutTimer
            snap.timeoutTimer = nil
            snap.isActive = active
            snap.hasPendingDetectorBytes = s.detector.hasPendingBytes
            snap.lastProgress = s.lastProgress
            if let spec = timeoutSpec {
                let timer = DispatchSource.makeTimerSource(queue: timerQueue)
                let delayMs = max(10, Int(spec.0 * 1000.0))
                timer.schedule(deadline: .now() + .milliseconds(delayMs))
                timer.setEventHandler { [weak self] in
                    self?.handleTimeoutFired(expectedGeneration: generation, kind: spec.1)
                }
                snap.timeoutTimer = timer
                timer.resume()
            }
            return prev
        }
        oldTimer?.cancel()
    }

    private func cancelTimeoutTimer() {
        let oldTimer = snapshotLock.withLock { snap -> DispatchSourceTimer? in
            let prev = snap.timeoutTimer
            snap.timeoutTimer = nil
            return prev
        }
        oldTimer?.cancel()
    }

    private func cleanupActiveHandlesAndStaging(_ s: inout InternalState) {
        switch s.mode {
        case .receiving(var ctx):
            if let active = ctx.activeFile {
                try? active.fileHandle.close()
                try? FileManager.default.removeItem(at: active.stagingURL)
                ctx.activeFile = nil
            }
            s.mode = .receiving(ctx)
        case .sending(var ctx):
            try? ctx.currentHandle?.close()
            ctx.currentHandle = nil
            s.mode = .sending(ctx)
        case .idle, .awaitingFiles, .awaitingReceiveApproval:
            break
        }
    }

    private func handleTimeoutFired(expectedGeneration: UInt64, kind: TimeoutKind) {
        let outcome: (outgoing: [Data], progress: ZmodemTransferProgress?)? = ioLock.withLock {
            let stillCurrent = snapshotLock.withLock { snap -> Bool in
                snap.generation == expectedGeneration && snap.cancelRequestedGeneration == nil
            }
            guard stillCurrent else { return nil }

            var outgoing: [Data] = []
            var progress: ZmodemTransferProgress?

            switch protocolState.mode {
            case .idle:
                return nil

            case .receiving(var ctx) where kind == .postZfin && ctx.finSent:
                // Remote `sz` already exchanged ZEOF + ZFIN but dropped/omitted "OO".
                // Complete cleanly and return terminal to `.idle` instead of freezing forever.
                if let active = ctx.activeFile {
                    try? active.fileHandle.close()
                    try? FileManager.default.removeItem(at: active.stagingURL)
                    ctx.activeFile = nil
                }
                let lastCompleted = ctx.completedFiles.last
                let done = ZmodemTransferProgress(
                    direction: .receive,
                    phase: .completed,
                    currentFileName: lastCompleted?.filename,
                    currentFileIndex: ctx.completedFiles.count,
                    totalFiles: ctx.completedFiles.count,
                    bytesTransferred: ctx.totalBytesTransferred,
                    totalBytes: ctx.totalBytesTransferred,
                    completedFiles: ctx.completedFiles,
                    bytesPerSecond: Self.throughput(bytes: ctx.totalBytesTransferred, since: ctx.startedAt)
                )
                protocolState.lastProgress = done
                protocolState.mode = .idle
                protocolState.detector.reset()
                protocolState.decoder.reset()
                progress = done

            case .receiving(var ctx):
                if let active = ctx.activeFile {
                    try? active.fileHandle.close()
                    try? FileManager.default.removeItem(at: active.stagingURL)
                    ctx.activeFile = nil
                }
                outgoing.append(ZmodemConstants.cancelSequence)
                let failed = ZmodemTransferProgress(
                    direction: .receive,
                    phase: .failed("ZMODEM 接收超时，已自动恢复终端输出"),
                    currentFileName: protocolState.lastProgress.currentFileName,
                    currentFileIndex: ctx.completedFiles.count,
                    totalFiles: protocolState.lastProgress.totalFiles,
                    bytesTransferred: ctx.totalBytesTransferred,
                    totalBytes: protocolState.lastProgress.totalBytes,
                    completedFiles: ctx.completedFiles,
                    errorMessage: "ZMODEM 接收超时，已自动恢复终端输出"
                )
                protocolState.lastProgress = failed
                protocolState.mode = .idle
                protocolState.detector.reset()
                protocolState.decoder.reset()
                progress = failed

            case .sending(var ctx):
                try? ctx.currentHandle?.close()
                ctx.currentHandle = nil
                outgoing.append(ZmodemConstants.cancelSequence)
                let failed = ZmodemTransferProgress(
                    direction: .send,
                    phase: .failed("ZMODEM 发送超时，已自动恢复终端输出"),
                    currentFileName: ctx.currentFileName.isEmpty ? nil : ctx.currentFileName,
                    currentFileIndex: ctx.currentIndex,
                    totalFiles: ctx.files.count,
                    bytesTransferred: ctx.totalBytesSentBeforeCurrent + ctx.currentOffset,
                    totalBytes: ctx.totalBytesAllFiles,
                    completedFiles: ctx.completedFiles,
                    errorMessage: "ZMODEM 发送超时，已自动恢复终端输出"
                )
                protocolState.lastProgress = failed
                protocolState.mode = .idle
                protocolState.detector.reset()
                protocolState.decoder.reset()
                progress = failed

            case .awaitingFiles:
                let failed = ZmodemTransferProgress(
                    direction: .send,
                    phase: .failed("等待选择 ZMODEM 上传文件超时"),
                    errorMessage: "等待选择 ZMODEM 上传文件超时"
                )
                protocolState.lastProgress = failed
                protocolState.mode = .idle
                protocolState.detector.reset()
                protocolState.decoder.reset()
                progress = failed

            case .awaitingReceiveApproval:
                outgoing.append(ZmodemConstants.cancelSequence)
                let failed = ZmodemTransferProgress(
                    direction: .receive,
                    phase: .cancelled,
                    errorMessage: "等待确认 ZMODEM 下载超时，已取消接收"
                )
                protocolState.lastProgress = failed
                protocolState.mode = .idle
                protocolState.detector.reset()
                protocolState.decoder.reset()
                progress = failed
            }

            let nextGen = snapshotLock.withLock { snap -> UInt64 in
                snap.generation &+= 1
                return snap.generation
            }
            syncSnapshotAndTimer(from: protocolState, generation: nextGen)
            return (outgoing, progress)
        }

        guard let outcome else { return }
        for chunk in outcome.outgoing {
            onSendBytes(chunk)
        }
        if let progress = outcome.progress {
            onProgress?(progress)
        }
    }

    private func reconcilePendingCancelUnderIOLock() -> Bool {
        let shouldReset = snapshotLock.withLock { snap -> Bool in
            guard snap.cancelRequestedGeneration != nil else { return false }
            snap.cancelRequestedGeneration = nil
            return true
        }
        guard shouldReset else { return false }
        cleanupActiveHandlesAndStaging(&protocolState)
        protocolState.queuedSendFiles.removeAll()
        protocolState.mode = .idle
        protocolState.detector.reset()
        protocolState.decoder.reset()
        let latestProgress = snapshotLock.withLock { $0.lastProgress }
        protocolState.lastProgress = latestProgress
        return true
    }

    /// Consumes incoming bytes from the remote PTY.
    /// Returns any non-ZMODEM bytes that should be rendered in the terminal.
    @discardableResult
    public func consumeIncomingBytes(_ data: Data) -> Data {
        guard !data.isEmpty else { return Data() }

        let result: (
            passthrough: Data,
            pendingOutgoing: [Data],
            pendingProgress: [ZmodemTransferProgress],
            pendingSendRequest: ZmodemHeader?,
            shouldRequestReceiveApproval: Bool
        ) = ioLock.withLock {
            _ = reconcilePendingCancelUnderIOLock()
            let generation = snapshotLock.withLock { $0.generation }

            var pendingOutgoing: [Data] = []
            var pendingProgress: [ZmodemTransferProgress] = []
            var pendingSendRequest: ZmodemHeader?
            var shouldRequestReceiveApproval = false
            var passthrough = Data()
            var remainingToProcess = data

            while !remainingToProcess.isEmpty {
                if snapshotLock.withLock({ $0.cancelRequestedGeneration != nil }) {
                    _ = reconcilePendingCancelUnderIOLock()
                    break
                }

                switch protocolState.mode {
                case .idle:
                    if protocolState.pendingCancelTailCAN > 0 || protocolState.pendingCancelTailBS > 0 {
                        let bytes = Array(remainingToProcess)
                        var idx = 0
                        while idx < bytes.count && protocolState.pendingCancelTailCAN > 0 && bytes[idx] == ZmodemConstants.zdle {
                            idx += 1
                            protocolState.pendingCancelTailCAN -= 1
                        }
                        while idx < bytes.count && protocolState.pendingCancelTailBS > 0 && bytes[idx] == ZmodemConstants.bs {
                            protocolState.pendingCancelTailCAN = 0
                            idx += 1
                            protocolState.pendingCancelTailBS -= 1
                        }
                        if idx < bytes.count {
                            protocolState.pendingCancelTailCAN = 0
                            protocolState.pendingCancelTailBS = 0
                            remainingToProcess = Data(bytes[idx...])
                        } else {
                            remainingToProcess = Data()
                            continue
                        }
                    }

                    let scan = protocolState.detector.consume(remainingToProcess)
                    if !scan.passthroughData.isEmpty {
                        passthrough.append(scan.passthroughData)
                    }
                    remainingToProcess = Data()

                    if let trigger = scan.detectedTrigger {
                        switch trigger {
                        case .receiveReady:
                            protocolState.decoder.reset()
                            if onReceiveRequested != nil {
                                // Require explicit user approval before answering ZRINIT and writing to disk.
                                var held = scan.remainingZmodemData
                                if held.count > 131_072 {
                                    held = Data(held.prefix(131_072))
                                }
                                protocolState.mode = .awaitingReceiveApproval(pendingData: held)
                                let progress = ZmodemTransferProgress(
                                    direction: .receive,
                                    phase: .handshaking
                                )
                                protocolState.lastProgress = progress
                                pendingProgress.append(progress)
                                shouldRequestReceiveApproval = true
                                remainingToProcess = Data()
                            } else {
                                protocolState.mode = .receiving(ReceiveContext())
                                let progress = ZmodemTransferProgress(
                                    direction: .receive,
                                    phase: .handshaking
                                )
                                protocolState.lastProgress = progress
                                pendingProgress.append(progress)
                                remainingToProcess = scan.remainingZmodemData
                            }

                        case .sendRequested(let remoteHeader):
                            if !protocolState.queuedSendFiles.isEmpty {
                                let files = protocolState.queuedSendFiles
                                protocolState.queuedSendFiles.removeAll()
                                beginSendingLocked(
                                    &protocolState,
                                    files: files,
                                    remoteHeader: remoteHeader,
                                    outgoing: &pendingOutgoing,
                                    progressOut: &pendingProgress
                                )
                            } else {
                                protocolState.mode = .awaitingFiles(remoteHeader: remoteHeader)
                                let progress = ZmodemTransferProgress(
                                    direction: .send,
                                    phase: .awaitingFiles
                                )
                                protocolState.lastProgress = progress
                                pendingProgress.append(progress)
                                pendingSendRequest = remoteHeader
                            }

                        case .cancelled:
                            let progress = ZmodemTransferProgress(
                                direction: protocolState.lastProgress.direction,
                                phase: .cancelled,
                                completedFiles: protocolState.lastProgress.completedFiles,
                                errorMessage: ZmodemError.cancelled.localizedDescription
                            )
                            protocolState.lastProgress = progress
                            pendingProgress.append(progress)
                            remainingToProcess = scan.remainingZmodemData
                        }
                    }

                case .awaitingReceiveApproval(var pendingData):
                    // Hold a bounded prefix of remote ZMODEM frames until user approves or rejects.
                    let remainingCap = max(0, 131_072 - pendingData.count)
                    if remainingCap > 0 {
                        pendingData.append(remainingToProcess.prefix(remainingCap))
                    }
                    protocolState.mode = .awaitingReceiveApproval(pendingData: pendingData)
                    remainingToProcess = Data()

                case .awaitingFiles:
                    // Ignore terminal echo noise until caller either calls `startSending(files:)` or `cancel()`.
                    let scan = protocolState.detector.consume(remainingToProcess)
                    if !scan.passthroughData.isEmpty {
                        passthrough.append(scan.passthroughData)
                    }
                    if case .cancelled = scan.detectedTrigger {
                        protocolState.mode = .idle
                        let progress = ZmodemTransferProgress(
                            direction: .send,
                            phase: .cancelled,
                            errorMessage: ZmodemError.cancelled.localizedDescription
                        )
                        protocolState.lastProgress = progress
                        pendingProgress.append(progress)
                    }
                    remainingToProcess = Data()

                case .receiving, .sending:
                    let currentChunk = remainingToProcess
                    remainingToProcess = Data()

                    var leftover: Data?
                    currentChunk.withUnsafeBytes { raw in
                        let bytes = raw.bindMemory(to: UInt8.self)
                        var offset = 0
                        while offset < bytes.count {
                            if snapshotLock.withLock({ $0.cancelRequestedGeneration != nil }) {
                                _ = reconcilePendingCancelUnderIOLock()
                                break
                            }
                            let step = protocolState.decoder.consumeNextEvent(in: bytes, from: offset)
                            offset = step.nextIndex
                            guard let event = step.event else {
                                break
                            }
                            switch protocolState.mode {
                            case .receiving:
                                handleReceiveEventLocked(
                                    &protocolState,
                                    event: event,
                                    outgoing: &pendingOutgoing,
                                    progressOut: &pendingProgress
                                )
                            case .sending:
                                handleSendEventLocked(
                                    &protocolState,
                                    event: event,
                                    outgoing: &pendingOutgoing,
                                    progressOut: &pendingProgress
                                )
                            case .idle, .awaitingFiles, .awaitingReceiveApproval:
                                break
                            }

                            // If session returned to idle mid-packet (e.g. after "OO" or cancel),
                            // consume any trailing abort CAN/BS bytes (even across packet splits),
                            // then pass remaining bytes back through the idle detector.
                            if case .idle = protocolState.mode {
                                if case .cancelled = protocolState.lastProgress.phase {
                                    protocolState.pendingCancelTailCAN = 5
                                    protocolState.pendingCancelTailBS = 5
                                }
                                if offset < bytes.count {
                                    leftover = Data(bytes[offset..<bytes.count])
                                }
                                break
                            }
                        }
                    }
                    if let leftover {
                        remainingToProcess = leftover
                    }
                }
            }

            let cancelledDuringProcessing = snapshotLock.withLock { $0.cancelRequestedGeneration != nil }
            if cancelledDuringProcessing {
                _ = reconcilePendingCancelUnderIOLock()
                return (passthrough, [], [], nil, false)
            }

            let nextGeneration = snapshotLock.withLock { snap -> UInt64 in
                snap.generation = generation &+ 1
                return snap.generation
            }
            syncSnapshotAndTimer(from: protocolState, generation: nextGeneration)
            return (passthrough, pendingOutgoing, pendingProgress, pendingSendRequest, shouldRequestReceiveApproval)
        }

        if !result.passthrough.isEmpty {
            onPassthroughBytes?(result.passthrough)
        }
        for progress in result.pendingProgress {
            onProgress?(progress)
        }
        for chunk in result.pendingOutgoing {
            onSendBytes(chunk)
        }
        if let pendingSendRequest = result.pendingSendRequest {
            onSendRequested?(pendingSendRequest)
        }
        if result.shouldRequestReceiveApproval {
            onReceiveRequested?()
        }

        return result.passthrough
    }

    /// Approves a pending remote-initiated ZMODEM download (`.awaitingReceiveApproval`) and resumes handshake.
    public func approvePendingReceive() {
        let replay: Data? = ioLock.withLock { () -> Data? in
            _ = reconcilePendingCancelUnderIOLock()
            guard case .awaitingReceiveApproval(let pendingData) = protocolState.mode else {
                return nil
            }
            protocolState.decoder.reset()
            protocolState.mode = .receiving(ReceiveContext())
            let nextGen = snapshotLock.withLock { snap -> UInt64 in
                snap.generation &+= 1
                return snap.generation
            }
            syncSnapshotAndTimer(from: protocolState, generation: nextGen)
            return pendingData
        }
        guard let replay else { return }
        if !replay.isEmpty {
            _ = consumeIncomingBytes(replay)
        } else {
            onSendBytes(makeZRINITHeader().encode())
        }
    }

    /// Rejects a pending remote-initiated ZMODEM download, aborting the remote `sz` cleanly.
    public func rejectPendingReceive() {
        let rejectedProgress: ZmodemTransferProgress? = ioLock.withLock { () -> ZmodemTransferProgress? in
            _ = reconcilePendingCancelUnderIOLock()
            guard case .awaitingReceiveApproval = protocolState.mode else { return nil }
            let progress = ZmodemTransferProgress(
                direction: .receive,
                phase: .cancelled,
                errorMessage: "已拒绝远端发起的 ZMODEM 文件传输"
            )
            protocolState.lastProgress = progress
            protocolState.mode = .idle
            protocolState.detector.reset()
            protocolState.decoder.reset()
            let nextGen = snapshotLock.withLock { snap -> UInt64 in
                snap.generation &+= 1
                return snap.generation
            }
            syncSnapshotAndTimer(from: protocolState, generation: nextGen)
            return progress
        }
        guard let rejectedProgress else { return }
        onSendBytes(ZmodemConstants.cancelSequence)
        onProgress?(rejectedProgress)
    }

    /// Flushes any held ambiguous idle bytes (e.g. trailing `*` or `r`) to terminal passthrough.
    @discardableResult
    public func flushIdlePassthrough() -> Data {
        let flushed = ioLock.withLock { () -> Data in
            _ = reconcilePendingCancelUnderIOLock()
            guard case .idle = protocolState.mode else { return Data() }
            let out = protocolState.detector.flushIdlePending()
            snapshotLock.withLock { snap in
                snap.hasPendingDetectorBytes = protocolState.detector.hasPendingBytes
            }
            return out
        }
        if !flushed.isEmpty {
            onPassthroughBytes?(flushed)
        }
        return flushed
    }

    /// Queues local files for upload. If remote `rz` has already sent `ZRINIT` (`.awaitingFiles`),
    /// starts sending immediately; otherwise if `sendZRQINIT` is true, sends `ZRQINIT` to initiate handshake.
    public func startSending(files: [URL], sendZRQINIT: Bool = false) throws {
        let validFiles = try validateSendFiles(files)

        let result: (pendingOutgoing: [Data], pendingProgress: [ZmodemTransferProgress]) = ioLock.withLock {
            _ = reconcilePendingCancelUnderIOLock()
            var pendingOutgoing: [Data] = []
            var pendingProgress: [ZmodemTransferProgress] = []

            switch protocolState.mode {
            case .awaitingFiles(let remoteHeader):
                beginSendingLocked(
                    &protocolState,
                    files: validFiles,
                    remoteHeader: remoteHeader,
                    outgoing: &pendingOutgoing,
                    progressOut: &pendingProgress
                )
            case .idle:
                if sendZRQINIT {
                    let totalBytes = Self.totalSize(of: validFiles)
                    let ctx = SendContext(
                        files: validFiles,
                        useCRC32: preferCRC32,
                        remoteBufferSize: 0,
                        phase: .waitingZRINIT,
                        totalBytesAllFiles: totalBytes
                    )
                    protocolState.decoder.reset()
                    protocolState.detector.reset()
                    protocolState.mode = .sending(ctx)
                    let progress = ZmodemTransferProgress(
                        direction: .send,
                        phase: .handshaking,
                        currentFileIndex: 0,
                        totalFiles: validFiles.count,
                        bytesTransferred: 0,
                        totalBytes: totalBytes
                    )
                    protocolState.lastProgress = progress
                    pendingProgress.append(progress)
                    pendingOutgoing.append(ZmodemHeader(encoding: .hex, type: .zrqinit).encode())
                } else {
                    protocolState.queuedSendFiles = validFiles
                }
            case .receiving, .sending, .awaitingReceiveApproval:
                protocolState.queuedSendFiles = validFiles
            }

            let nextGen = snapshotLock.withLock { snap -> UInt64 in
                snap.generation &+= 1
                return snap.generation
            }
            syncSnapshotAndTimer(from: protocolState, generation: nextGen)
            return (pendingOutgoing, pendingProgress)
        }

        for progress in result.pendingProgress {
            onProgress?(progress)
        }
        for chunk in result.pendingOutgoing {
            onSendBytes(chunk)
        }
    }

    /// Cancels any active or awaiting transfer and emits the standard 5x CAN + 5x BS abort sequence.
    /// Never stalls the caller (e.g. `@MainActor`) on in-flight disk writes or `fsync`.
    public func cancel() {
        let fastOutcome: (shouldSendCancel: Bool, progressToEmit: ZmodemTransferProgress?, oldTimer: DispatchSourceTimer?) = snapshotLock.withLock { snap in
            let prevTimer = snap.timeoutTimer
            snap.timeoutTimer = nil
            snap.generation &+= 1
            snap.cancelRequestedGeneration = snap.generation
            guard snap.isActive else {
                snap.hasPendingDetectorBytes = false
                return (false, nil, prevTimer)
            }
            snap.isActive = false
            snap.hasPendingDetectorBytes = false
            let cancelled = ZmodemTransferProgress(
                direction: snap.lastProgress.direction,
                phase: .cancelled,
                currentFileName: snap.lastProgress.currentFileName,
                currentFileIndex: snap.lastProgress.currentFileIndex,
                totalFiles: snap.lastProgress.totalFiles,
                bytesTransferred: snap.lastProgress.bytesTransferred,
                totalBytes: snap.lastProgress.totalBytes,
                completedFiles: snap.lastProgress.completedFiles,
                errorMessage: ZmodemError.cancelled.localizedDescription
            )
            snap.lastProgress = cancelled
            return (true, cancelled, prevTimer)
        }
        fastOutcome.oldTimer?.cancel()

        // Try immediate cleanup if ioLock is uncontended; otherwise clean up asynchronously on timerQueue.
        if ioLock.try() {
            _ = reconcilePendingCancelUnderIOLock()
            ioLock.unlock()
        } else {
            timerQueue.async { [weak self] in
                guard let self else { return }
                self.ioLock.withLock {
                    _ = self.reconcilePendingCancelUnderIOLock()
                }
            }
        }

        if fastOutcome.shouldSendCancel {
            onSendBytes(ZmodemConstants.cancelSequence)
        }
        if let progressToEmit = fastOutcome.progressToEmit {
            onProgress?(progressToEmit)
        }
    }

    /// Resets session state back to idle without sending abort bytes.
    public func reset() {
        cancelTimeoutTimer()
        ioLock.withLock {
            cleanupActiveHandlesAndStaging(&protocolState)
            protocolState.mode = .idle
            protocolState.detector.reset()
            protocolState.decoder.reset()
            protocolState.queuedSendFiles.removeAll()
            protocolState.lastProgress = ZmodemTransferProgress(direction: .receive, phase: .idle)
            snapshotLock.withLock { snap in
                snap.generation &+= 1
                snap.cancelRequestedGeneration = nil
                snap.isActive = false
                snap.hasPendingDetectorBytes = false
                snap.lastProgress = protocolState.lastProgress
            }
        }
    }

    // MARK: - Receive State Machine

    private func handleReceiveEventLocked(
        _ s: inout InternalState,
        event: ZmodemDecoderEvent,
        outgoing: inout [Data],
        progressOut: inout [ZmodemTransferProgress]
    ) {
        guard case .receiving(var ctx) = s.mode else { return }

        switch event {
        case .header(let header):
            switch header.type {
            case .zrqinit:
                outgoing.append(makeZRINITHeader().encode())
                s.mode = .receiving(ctx)

            case .zsinit:
                ctx.expectingSubpacketFor = .zsinit
                s.decoder.expectDataSubpacket(useCRC32: header.encoding == .bin32)
                s.mode = .receiving(ctx)

            case .zfile:
                if let prev = ctx.activeFile {
                    try? prev.fileHandle.close()
                    try? FileManager.default.removeItem(at: prev.stagingURL)
                    ctx.activeFile = nil
                }
                ctx.expectingSubpacketFor = .zfile
                s.decoder.expectDataSubpacket(useCRC32: header.encoding == .bin32)
                s.mode = .receiving(ctx)

            case .zdata:
                guard let active = ctx.activeFile else {
                    failReceiveLocked(&s, ctx: &ctx, error: .unexpectedFrame(.zdata), outgoing: &outgoing, progressOut: &progressOut)
                    return
                }
                let incomingOffset = UInt64(header.position)
                let offsetMatches = (incomingOffset == active.bytesWritten)
                if !offsetMatches {
                    outgoing.append(
                        ZmodemHeader(
                            encoding: .hex,
                            type: .zrpos,
                            position: UInt32(truncatingIfNeeded: active.bytesWritten)
                        ).encode()
                    )
                    // Do not enter `.readingSubpacket` after sending ZRPOS; the sender may abort
                    // the mismatched subpacket mid-stream and transmit a resynchronized header.
                    ctx.expectingSubpacketFor = nil
                    s.decoder.reset()
                    s.mode = .receiving(ctx)
                    return
                }
                ctx.expectingSubpacketFor = .zdata(offsetMatches: true)
                s.decoder.expectDataSubpacket(useCRC32: header.encoding == .bin32)
                s.mode = .receiving(ctx)

            case .zeof:
                guard let active = ctx.activeFile else {
                    failReceiveLocked(&s, ctx: &ctx, error: .unexpectedFrame(.zeof), outgoing: &outgoing, progressOut: &progressOut)
                    return
                }
                let remoteEOF = UInt64(header.position)
                if remoteEOF != active.bytesWritten {
                    outgoing.append(
                        ZmodemHeader(
                            encoding: .hex,
                            type: .zrpos,
                            position: UInt32(truncatingIfNeeded: active.bytesWritten)
                        ).encode()
                    )
                    s.mode = .receiving(ctx)
                    return
                }

                do {
                    try active.fileHandle.synchronize()
                    try active.fileHandle.close()
                    let finalURL = try Self.finalizeStagingFile(
                        stagingURL: active.stagingURL,
                        intendedDestinationURL: active.destinationURL,
                        rawFilename: active.rawFilename,
                        in: downloadDirectory,
                        policy: securityPolicy
                    )
                    let finished = ZmodemCompletedFile(
                        filename: finalURL.lastPathComponent,
                        localURL: finalURL,
                        bytesTransferred: active.bytesWritten
                    )
                    ctx.completedFiles.append(finished)
                    ctx.activeFile = nil
                    ctx.expectingSubpacketFor = nil
                    ctx.consecutiveErrors = 0

                    let progress = ZmodemTransferProgress(
                        direction: .receive,
                        phase: .transferring,
                        currentFileName: finished.filename,
                        currentFileIndex: ctx.completedFiles.count,
                        totalFiles: nil,
                        bytesTransferred: active.bytesWritten,
                        totalBytes: active.expectedSize ?? active.bytesWritten,
                        completedFiles: ctx.completedFiles,
                        bytesPerSecond: Self.throughput(bytes: ctx.totalBytesTransferred, since: ctx.startedAt)
                    )
                    s.lastProgress = progress
                    progressOut.append(progress)

                    outgoing.append(makeZRINITHeader().encode())
                    s.mode = .receiving(ctx)
                } catch {
                    try? active.fileHandle.close()
                    try? FileManager.default.removeItem(at: active.stagingURL)
                    ctx.activeFile = nil
                    failReceiveLocked(&s, ctx: &ctx, error: .ioError(error.localizedDescription), outgoing: &outgoing, progressOut: &progressOut)
                }

            case .zfin:
                if let active = ctx.activeFile {
                    try? active.fileHandle.close()
                    try? FileManager.default.removeItem(at: active.stagingURL)
                    ctx.activeFile = nil
                }
                ctx.finSent = true
                outgoing.append(ZmodemHeader(encoding: .hex, type: .zfin).encode())
                s.decoder.expectOverAndOut()
                s.mode = .receiving(ctx)

            case .zabort, .zcan:
                cancelReceiveLocked(&s, ctx: &ctx, progressOut: &progressOut)

            default:
                s.mode = .receiving(ctx)
            }

        case .dataSubpacket(let payload, let end):
            guard let target = ctx.expectingSubpacketFor else {
                s.mode = .receiving(ctx)
                return
            }

            switch target {
            case .zsinit:
                if end.expectsAck || !end.frameContinues {
                    outgoing.append(ZmodemHeader(encoding: .hex, type: .zack, position: 0).encode())
                }
                if !end.frameContinues {
                    ctx.expectingSubpacketFor = nil
                }
                s.mode = .receiving(ctx)

            case .zfile:
                if !end.frameContinues {
                    ctx.expectingSubpacketFor = nil
                }
                guard let info = ZmodemFileInfo.decodeSubpacketPayload(payload) else {
                    failReceiveLocked(&s, ctx: &ctx, error: .malformedFrame("Invalid ZFILE metadata"), outgoing: &outgoing, progressOut: &progressOut)
                    return
                }
                if let declaredSize = info.fileSize, declaredSize > securityPolicy.maxFileSizeBytes {
                    failReceiveLocked(
                        &s,
                        ctx: &ctx,
                        error: .fileTooLarge(
                            filename: info.rawFilename,
                            size: declaredSize,
                            maxAllowed: securityPolicy.maxFileSizeBytes
                        ),
                        outgoing: &outgoing,
                        progressOut: &progressOut
                    )
                    return
                }

                do {
                    try FileManager.default.createDirectory(
                        at: downloadDirectory,
                        withIntermediateDirectories: true
                    )
                    let destinationURL = try ZmodemPathSanitizer.resolveUniqueDestinationURL(
                        filename: info.rawFilename,
                        in: downloadDirectory,
                        policy: securityPolicy
                    )
                    let safeName = destinationURL.lastPathComponent
                    let stagingURL = downloadDirectory.appendingPathComponent(
                        ".\(safeName).\(UUID().uuidString.prefix(8)).aetherpart",
                        isDirectory: false
                    )
                    let handle = try Self.openExclusiveFileForWrite(at: stagingURL, allowOverwrite: false)
                    ctx.activeFile = ReceiveContext.ActiveFile(
                        rawFilename: info.rawFilename,
                        filename: safeName,
                        destinationURL: destinationURL,
                        stagingURL: stagingURL,
                        fileHandle: handle,
                        expectedSize: info.fileSize,
                        bytesWritten: 0,
                        useCRC32: preferCRC32
                    )
                    ctx.consecutiveErrors = 0

                    let progress = ZmodemTransferProgress(
                        direction: .receive,
                        phase: .transferring,
                        currentFileName: safeName,
                        currentFileIndex: ctx.completedFiles.count,
                        totalFiles: info.filesRemaining.map { ctx.completedFiles.count + $0 },
                        bytesTransferred: 0,
                        totalBytes: info.fileSize,
                        completedFiles: ctx.completedFiles
                    )
                    s.lastProgress = progress
                    progressOut.append(progress)

                    outgoing.append(ZmodemHeader(encoding: .hex, type: .zrpos, position: 0).encode())
                    s.mode = .receiving(ctx)
                } catch let err as ZmodemError {
                    failReceiveLocked(&s, ctx: &ctx, error: err, outgoing: &outgoing, progressOut: &progressOut)
                } catch {
                    failReceiveLocked(&s, ctx: &ctx, error: .ioError(error.localizedDescription), outgoing: &outgoing, progressOut: &progressOut)
                }

            case .zdata(let offsetMatches):
                if !end.frameContinues {
                    ctx.expectingSubpacketFor = nil
                }
                guard offsetMatches, var active = ctx.activeFile else {
                    s.mode = .receiving(ctx)
                    return
                }

                let nextBytesWritten = active.bytesWritten + UInt64(payload.count)
                if nextBytesWritten > securityPolicy.maxFileSizeBytes {
                    let staging = active.stagingURL
                    try? active.fileHandle.close()
                    try? FileManager.default.removeItem(at: staging)
                    ctx.activeFile = nil
                    failReceiveLocked(
                        &s,
                        ctx: &ctx,
                        error: .fileTooLarge(
                            filename: active.filename,
                            size: nextBytesWritten,
                            maxAllowed: securityPolicy.maxFileSizeBytes
                        ),
                        outgoing: &outgoing,
                        progressOut: &progressOut
                    )
                    return
                }

                do {
                    if !payload.isEmpty {
                        try active.fileHandle.write(contentsOf: payload)
                    }
                    active.bytesWritten = nextBytesWritten
                    ctx.activeFile = active
                    ctx.totalBytesTransferred += UInt64(payload.count)
                    ctx.consecutiveErrors = 0

                    if end.expectsAck {
                        outgoing.append(
                            ZmodemHeader(
                                encoding: .hex,
                                type: .zack,
                                position: UInt32(truncatingIfNeeded: active.bytesWritten)
                            ).encode()
                        )
                    }

                    let progress = ZmodemTransferProgress(
                        direction: .receive,
                        phase: .transferring,
                        currentFileName: active.filename,
                        currentFileIndex: ctx.completedFiles.count,
                        totalFiles: s.lastProgress.totalFiles,
                        bytesTransferred: active.bytesWritten,
                        totalBytes: active.expectedSize,
                        completedFiles: ctx.completedFiles,
                        bytesPerSecond: Self.throughput(bytes: ctx.totalBytesTransferred, since: ctx.startedAt)
                    )
                    s.lastProgress = progress
                    progressOut.append(progress)
                    s.mode = .receiving(ctx)
                } catch {
                    failReceiveLocked(&s, ctx: &ctx, error: .ioError(error.localizedDescription), outgoing: &outgoing, progressOut: &progressOut)
                }
            }

        case .overAndOut:
            if let active = ctx.activeFile {
                try? active.fileHandle.close()
                try? FileManager.default.removeItem(at: active.stagingURL)
                ctx.activeFile = nil
            }
            let lastCompleted = ctx.completedFiles.last
            let progress = ZmodemTransferProgress(
                direction: .receive,
                phase: .completed,
                currentFileName: lastCompleted?.filename,
                currentFileIndex: ctx.completedFiles.count,
                totalFiles: ctx.completedFiles.count,
                bytesTransferred: ctx.totalBytesTransferred,
                totalBytes: ctx.totalBytesTransferred,
                completedFiles: ctx.completedFiles,
                bytesPerSecond: Self.throughput(bytes: ctx.totalBytesTransferred, since: ctx.startedAt)
            )
            s.lastProgress = progress
            progressOut.append(progress)
            s.mode = .idle
            s.detector.reset()
            s.decoder.reset()

        case .cancel:
            cancelReceiveLocked(&s, ctx: &ctx, progressOut: &progressOut)

        case .error(let err):
            ctx.consecutiveErrors += 1
            ctx.expectingSubpacketFor = nil
            if ctx.consecutiveErrors >= Self.maxConsecutiveErrors {
                failReceiveLocked(&s, ctx: &ctx, error: err, outgoing: &outgoing, progressOut: &progressOut)
                return
            }
            if let active = ctx.activeFile {
                outgoing.append(
                    ZmodemHeader(
                        encoding: .hex,
                        type: .zrpos,
                        position: UInt32(truncatingIfNeeded: active.bytesWritten)
                    ).encode()
                )
            } else {
                outgoing.append(ZmodemHeader(encoding: .hex, type: .znak).encode())
            }
            s.mode = .receiving(ctx)
        }
    }

    private func failReceiveLocked(
        _ s: inout InternalState,
        ctx: inout ReceiveContext,
        error: ZmodemError,
        outgoing: inout [Data],
        progressOut: inout [ZmodemTransferProgress]
    ) {
        if let active = ctx.activeFile {
            try? active.fileHandle.close()
            try? FileManager.default.removeItem(at: active.stagingURL)
            ctx.activeFile = nil
        }
        outgoing.append(ZmodemConstants.cancelSequence)
        let progress = ZmodemTransferProgress(
            direction: .receive,
            phase: .failed(error.localizedDescription),
            currentFileName: s.lastProgress.currentFileName,
            currentFileIndex: ctx.completedFiles.count,
            totalFiles: s.lastProgress.totalFiles,
            bytesTransferred: ctx.totalBytesTransferred,
            totalBytes: s.lastProgress.totalBytes,
            completedFiles: ctx.completedFiles,
            errorMessage: error.localizedDescription
        )
        s.lastProgress = progress
        progressOut.append(progress)
        s.mode = .idle
        s.detector.reset()
        s.decoder.reset()
    }

    private func cancelReceiveLocked(
        _ s: inout InternalState,
        ctx: inout ReceiveContext,
        progressOut: inout [ZmodemTransferProgress]
    ) {
        if let active = ctx.activeFile {
            try? active.fileHandle.close()
            try? FileManager.default.removeItem(at: active.stagingURL)
            ctx.activeFile = nil
        }
        let progress = ZmodemTransferProgress(
            direction: .receive,
            phase: .cancelled,
            currentFileName: s.lastProgress.currentFileName,
            currentFileIndex: ctx.completedFiles.count,
            totalFiles: s.lastProgress.totalFiles,
            bytesTransferred: ctx.totalBytesTransferred,
            totalBytes: s.lastProgress.totalBytes,
            completedFiles: ctx.completedFiles,
            errorMessage: ZmodemError.cancelled.localizedDescription
        )
        s.lastProgress = progress
        progressOut.append(progress)
        s.mode = .idle
        s.detector.reset()
        s.decoder.reset()
    }

    // MARK: - Send State Machine

    private func beginSendingLocked(
        _ s: inout InternalState,
        files: [URL],
        remoteHeader: ZmodemHeader,
        outgoing: inout [Data],
        progressOut: inout [ZmodemTransferProgress]
    ) {
        let totalBytes = Self.totalSize(of: files)
        var ctx = SendContext(
            files: files,
            useCRC32: preferCRC32 && remoteHeader.capabilities.contains(.canFC32),
            escapeControlChars: remoteHeader.capabilities.contains(.escapeControl),
            remoteBufferSize: remoteHeader.bufferSize,
            phase: .waitingZRPOS,
            totalBytesAllFiles: totalBytes
        )
        s.decoder.reset()
        s.detector.reset()
        sendCurrentZFileLocked(&s, ctx: &ctx, outgoing: &outgoing, progressOut: &progressOut)
    }

    private func handleSendEventLocked(
        _ s: inout InternalState,
        event: ZmodemDecoderEvent,
        outgoing: inout [Data],
        progressOut: inout [ZmodemTransferProgress]
    ) {
        guard case .sending(var ctx) = s.mode else { return }

        switch event {
        case .header(let header):
            switch header.type {
            case .zrinit:
                ctx.useCRC32 = preferCRC32 && header.capabilities.contains(.canFC32)
                ctx.escapeControlChars = header.capabilities.contains(.escapeControl)
                ctx.remoteBufferSize = header.bufferSize
                ctx.consecutiveErrors = 0

                switch ctx.phase {
                case .waitingZRINIT:
                    sendCurrentZFileLocked(&s, ctx: &ctx, outgoing: &outgoing, progressOut: &progressOut)

                case .waitingEOFConfirm:
                    try? ctx.currentHandle?.close()
                    ctx.currentHandle = nil
                    let completed = ZmodemCompletedFile(
                        filename: ctx.currentFileName,
                        localURL: ctx.files[ctx.currentIndex],
                        bytesTransferred: ctx.currentFileSize
                    )
                    ctx.completedFiles.append(completed)
                    ctx.totalBytesSentBeforeCurrent += ctx.currentFileSize
                    ctx.currentIndex += 1
                    ctx.lastRequestedOffset = nil
                    ctx.sameOffsetRetryCount = 0

                    if ctx.currentIndex < ctx.files.count {
                        sendCurrentZFileLocked(&s, ctx: &ctx, outgoing: &outgoing, progressOut: &progressOut)
                    } else {
                        ctx.phase = .waitingZFIN
                        outgoing.append(ZmodemHeader(encoding: .hex, type: .zfin).encode())
                        s.mode = .sending(ctx)
                    }

                case .waitingZRPOS, .waitingAck, .waitingZFIN:
                    s.mode = .sending(ctx)
                }

            case .zrpos:
                let requestedOffset = UInt64(header.position)
                guard requestedOffset <= ctx.currentFileSize else {
                    failSendLocked(
                        &s,
                        ctx: &ctx,
                        error: .malformedFrame("ZRPOS offset \(requestedOffset) exceeds file size \(ctx.currentFileSize)"),
                        outgoing: &outgoing,
                        progressOut: &progressOut
                    )
                    return
                }
                if ctx.lastRequestedOffset == requestedOffset {
                    ctx.sameOffsetRetryCount += 1
                    if ctx.sameOffsetRetryCount >= Self.maxConsecutiveErrors {
                        failSendLocked(&s, ctx: &ctx, error: .invalidCRC, outgoing: &outgoing, progressOut: &progressOut)
                        return
                    }
                } else {
                    ctx.lastRequestedOffset = requestedOffset
                    ctx.sameOffsetRetryCount = 0
                }
                ctx.consecutiveErrors = 0
                sendDataFromLocked(&s, ctx: &ctx, offset: requestedOffset, outgoing: &outgoing, progressOut: &progressOut)

            case .zack:
                if ctx.phase == .waitingAck {
                    ctx.consecutiveErrors = 0
                    sendDataFromLocked(&s, ctx: &ctx, offset: ctx.currentOffset, outgoing: &outgoing, progressOut: &progressOut)
                } else {
                    s.mode = .sending(ctx)
                }

            case .zskip:
                try? ctx.currentHandle?.close()
                ctx.currentHandle = nil
                ctx.currentIndex += 1
                ctx.lastRequestedOffset = nil
                ctx.sameOffsetRetryCount = 0
                if ctx.currentIndex < ctx.files.count {
                    sendCurrentZFileLocked(&s, ctx: &ctx, outgoing: &outgoing, progressOut: &progressOut)
                } else {
                    ctx.phase = .waitingZFIN
                    outgoing.append(ZmodemHeader(encoding: .hex, type: .zfin).encode())
                    s.mode = .sending(ctx)
                }

            case .zfin:
                try? ctx.currentHandle?.close()
                ctx.currentHandle = nil
                outgoing.append(ZmodemConstants.overAndOut)
                let lastCompleted = ctx.completedFiles.last
                let progress = ZmodemTransferProgress(
                    direction: .send,
                    phase: .completed,
                    currentFileName: lastCompleted?.filename,
                    currentFileIndex: ctx.completedFiles.count,
                    totalFiles: ctx.files.count,
                    bytesTransferred: ctx.totalBytesAllFiles,
                    totalBytes: ctx.totalBytesAllFiles,
                    completedFiles: ctx.completedFiles,
                    bytesPerSecond: Self.throughput(bytes: ctx.totalBytesAllFiles, since: ctx.startedAt)
                )
                s.lastProgress = progress
                progressOut.append(progress)
                s.mode = .idle
                s.detector.reset()
                s.decoder.reset()

            case .znak:
                ctx.consecutiveErrors += 1
                if ctx.consecutiveErrors >= Self.maxConsecutiveErrors {
                    failSendLocked(&s, ctx: &ctx, error: .invalidCRC, outgoing: &outgoing, progressOut: &progressOut)
                    return
                }
                if ctx.phase == .waitingZRPOS {
                    sendCurrentZFileLocked(&s, ctx: &ctx, outgoing: &outgoing, progressOut: &progressOut)
                } else {
                    // Resend from the start of the unacknowledged window rather than `ctx.currentOffset`
                    // (which already points to the end of the window) so corrupted blocks are never skipped.
                    sendDataFromLocked(&s, ctx: &ctx, offset: ctx.windowStartOffset, outgoing: &outgoing, progressOut: &progressOut)
                }

            case .zabort, .zcan:
                cancelSendLocked(&s, ctx: &ctx, progressOut: &progressOut)

            default:
                s.mode = .sending(ctx)
            }

        case .cancel:
            cancelSendLocked(&s, ctx: &ctx, progressOut: &progressOut)

        case .error(let err):
            ctx.consecutiveErrors += 1
            if ctx.consecutiveErrors >= Self.maxConsecutiveErrors {
                failSendLocked(&s, ctx: &ctx, error: err, outgoing: &outgoing, progressOut: &progressOut)
            } else {
                s.mode = .sending(ctx)
            }

        case .dataSubpacket, .overAndOut:
            s.mode = .sending(ctx)
        }
    }

    private func sendCurrentZFileLocked(
        _ s: inout InternalState,
        ctx: inout SendContext,
        outgoing: inout [Data],
        progressOut: inout [ZmodemTransferProgress]
    ) {
        let url = ctx.files[ctx.currentIndex]
        do {
            try? ctx.currentHandle?.close()
            let handle = try FileHandle(forReadingFrom: url)
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            let fileSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
            let modDate = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            let posixMode = (attrs[.posixPermissions] as? NSNumber)?.uint32Value ?? 0o644

            ctx.currentHandle = handle
            ctx.currentFileSize = fileSize
            ctx.currentFileName = url.lastPathComponent
            ctx.currentOffset = 0
            ctx.windowStartOffset = 0
            ctx.phase = .waitingZRPOS

            let encoding: ZmodemFrameEncoding = ctx.useCRC32 ? .bin32 : .bin16
            let zfileHeader = ZmodemHeader(encoding: encoding, type: .zfile, p0: 0, p1: 0, p2: 0, p3: 0)
            let remainingFiles = ctx.files.count - ctx.currentIndex
            let remainingBytes = ctx.totalBytesAllFiles >= ctx.totalBytesSentBeforeCurrent
                ? (ctx.totalBytesAllFiles - ctx.totalBytesSentBeforeCurrent)
                : 0
            let info = ZmodemFileInfo(
                rawFilename: url.lastPathComponent,
                fileSize: fileSize,
                modificationTime: UInt64(max(0, modDate)),
                mode: 0o100000 | posixMode,
                filesRemaining: remainingFiles,
                bytesRemaining: remainingBytes
            )
            var frame = zfileHeader.encode(escapeControlChars: ctx.escapeControlChars)
            frame.append(
                ZmodemEscaping.encodeDataSubpacket(
                    info.encodeSubpacketPayload(),
                    end: .zcrcw,
                    useCRC32: ctx.useCRC32,
                    escapeControlChars: ctx.escapeControlChars
                )
            )
            outgoing.append(frame)

            let progress = ZmodemTransferProgress(
                direction: .send,
                phase: .transferring,
                currentFileName: ctx.currentFileName,
                currentFileIndex: ctx.currentIndex,
                totalFiles: ctx.files.count,
                bytesTransferred: ctx.totalBytesSentBeforeCurrent,
                totalBytes: ctx.totalBytesAllFiles,
                completedFiles: ctx.completedFiles
            )
            s.lastProgress = progress
            progressOut.append(progress)
            s.mode = .sending(ctx)
        } catch {
            failSendLocked(&s, ctx: &ctx, error: .ioError(error.localizedDescription), outgoing: &outgoing, progressOut: &progressOut)
        }
    }

    private func sendDataFromLocked(
        _ s: inout InternalState,
        ctx: inout SendContext,
        offset: UInt64,
        outgoing: inout [Data],
        progressOut: inout [ZmodemTransferProgress]
    ) {
        guard let handle = ctx.currentHandle else {
            failSendLocked(&s, ctx: &ctx, error: .ioError("Missing file handle"), outgoing: &outgoing, progressOut: &progressOut)
            return
        }

        let encoding: ZmodemFrameEncoding = ctx.useCRC32 ? .bin32 : .bin16

        if offset >= ctx.currentFileSize {
            ctx.currentOffset = ctx.currentFileSize
            ctx.phase = .waitingEOFConfirm
            outgoing.append(
                ZmodemHeader(
                    encoding: encoding,
                    type: .zeof,
                    position: UInt32(truncatingIfNeeded: ctx.currentFileSize)
                ).encode(escapeControlChars: ctx.escapeControlChars)
            )
            s.mode = .sending(ctx)
            return
        }

        do {
            try handle.seek(toOffset: offset)
            ctx.windowStartOffset = offset
            ctx.currentOffset = offset

            var packet = ZmodemHeader(
                encoding: encoding,
                type: .zdata,
                position: UInt32(truncatingIfNeeded: offset)
            ).encode(escapeControlChars: ctx.escapeControlChars)

            // Bound in-flight ZDATA bursts even when peer advertises bufferSize == 0 (streaming)
            // so large uploads never buffer entire files in RAM or overflow PTY write backpressure.
            let maxStreamingWindow: UInt64 = 65_536
            let windowLimit: UInt64 = ctx.remoteBufferSize > 0
                ? min(UInt64(ctx.remoteBufferSize), maxStreamingWindow)
                : maxStreamingWindow
            var sentInWindow: UInt64 = 0
            var hitWindowBoundary = false

            while ctx.currentOffset < ctx.currentFileSize {
                let remainingInFile = ctx.currentFileSize - ctx.currentOffset
                let remainingInWindow = windowLimit - sentInWindow
                let readCount = Int(min(UInt64(chunkSize), min(remainingInFile, remainingInWindow)))
                guard readCount > 0 else {
                    hitWindowBoundary = true
                    break
                }

                let chunk = try handle.read(upToCount: readCount) ?? Data()
                if chunk.isEmpty {
                    break
                }

                ctx.currentOffset += UInt64(chunk.count)
                sentInWindow += UInt64(chunk.count)

                let isEOF = ctx.currentOffset >= ctx.currentFileSize
                let isWindowEnd = sentInWindow >= windowLimit && !isEOF
                let subpacketEnd: ZmodemSubpacketEnd
                if isEOF {
                    subpacketEnd = .zcrce
                } else if isWindowEnd {
                    subpacketEnd = .zcrcw
                    hitWindowBoundary = true
                } else {
                    subpacketEnd = .zcrcg
                }

                packet.append(
                    ZmodemEscaping.encodeDataSubpacket(
                        chunk,
                        end: subpacketEnd,
                        useCRC32: ctx.useCRC32,
                        escapeControlChars: ctx.escapeControlChars
                    )
                )

                if hitWindowBoundary {
                    break
                }
            }

            if hitWindowBoundary && ctx.currentOffset < ctx.currentFileSize {
                ctx.phase = .waitingAck
            } else {
                packet.append(
                    ZmodemHeader(
                        encoding: encoding,
                        type: .zeof,
                        position: UInt32(truncatingIfNeeded: ctx.currentOffset)
                    ).encode(escapeControlChars: ctx.escapeControlChars)
                )
                ctx.phase = .waitingEOFConfirm
            }

            outgoing.append(packet)

            let totalSent = ctx.totalBytesSentBeforeCurrent + ctx.currentOffset
            let progress = ZmodemTransferProgress(
                direction: .send,
                phase: .transferring,
                currentFileName: ctx.currentFileName,
                currentFileIndex: ctx.currentIndex,
                totalFiles: ctx.files.count,
                bytesTransferred: totalSent,
                totalBytes: ctx.totalBytesAllFiles,
                completedFiles: ctx.completedFiles,
                bytesPerSecond: Self.throughput(bytes: totalSent, since: ctx.startedAt)
            )
            s.lastProgress = progress
            progressOut.append(progress)
            s.mode = .sending(ctx)
        } catch {
            failSendLocked(&s, ctx: &ctx, error: .ioError(error.localizedDescription), outgoing: &outgoing, progressOut: &progressOut)
        }
    }

    private func failSendLocked(
        _ s: inout InternalState,
        ctx: inout SendContext,
        error: ZmodemError,
        outgoing: inout [Data],
        progressOut: inout [ZmodemTransferProgress]
    ) {
        try? ctx.currentHandle?.close()
        ctx.currentHandle = nil
        outgoing.append(ZmodemConstants.cancelSequence)
        let progress = ZmodemTransferProgress(
            direction: .send,
            phase: .failed(error.localizedDescription),
            currentFileName: ctx.currentFileName.isEmpty ? nil : ctx.currentFileName,
            currentFileIndex: ctx.currentIndex,
            totalFiles: ctx.files.count,
            bytesTransferred: ctx.totalBytesSentBeforeCurrent + ctx.currentOffset,
            totalBytes: ctx.totalBytesAllFiles,
            completedFiles: ctx.completedFiles,
            errorMessage: error.localizedDescription
        )
        s.lastProgress = progress
        progressOut.append(progress)
        s.mode = .idle
        s.detector.reset()
        s.decoder.reset()
    }

    private func cancelSendLocked(
        _ s: inout InternalState,
        ctx: inout SendContext,
        progressOut: inout [ZmodemTransferProgress]
    ) {
        try? ctx.currentHandle?.close()
        ctx.currentHandle = nil
        let progress = ZmodemTransferProgress(
            direction: .send,
            phase: .cancelled,
            currentFileName: ctx.currentFileName.isEmpty ? nil : ctx.currentFileName,
            currentFileIndex: ctx.currentIndex,
            totalFiles: ctx.files.count,
            bytesTransferred: ctx.totalBytesSentBeforeCurrent + ctx.currentOffset,
            totalBytes: ctx.totalBytesAllFiles,
            completedFiles: ctx.completedFiles,
            errorMessage: ZmodemError.cancelled.localizedDescription
        )
        s.lastProgress = progress
        progressOut.append(progress)
        s.mode = .idle
        s.detector.reset()
        s.decoder.reset()
    }

    // MARK: - Helpers

    private func makeZRINITHeader() -> ZmodemHeader {
        var caps: ZmodemCapabilityFlags = [.canFullDuplex, .canOverlapIO]
        if preferCRC32 {
            caps.insert(.canFC32)
        }
        return ZmodemHeader(
            encoding: .hex,
            type: .zrinit,
            bufferSize: 0,
            capabilities: caps
        )
    }

    private func validateSendFiles(_ files: [URL]) throws -> [URL] {
        guard !files.isEmpty else {
            throw ZmodemError.invalidFilename("No files provided")
        }
        let fm = FileManager.default
        let maxZmodemProtocolFileSize = UInt64(UInt32.max)
        for url in files {
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
                throw ZmodemError.ioError("File does not exist or is a directory: \(url.path)")
            }
            _ = try ZmodemPathSanitizer.sanitizeFilename(url.lastPathComponent, policy: securityPolicy)
            let fileSize = (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.uint64Value ?? 0
            if fileSize > maxZmodemProtocolFileSize {
                throw ZmodemError.fileTooLarge(
                    filename: url.lastPathComponent,
                    size: fileSize,
                    maxAllowed: maxZmodemProtocolFileSize
                )
            }
        }
        return files
    }

    private static func totalSize(of files: [URL]) -> UInt64 {
        let fm = FileManager.default
        return files.reduce(0) { sum, url in
            let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.uint64Value ?? 0
            return sum + size
        }
    }

    /// Atomically moves a completed `.aetherpart` staging file to its final destination.
    private static func finalizeStagingFile(
        stagingURL: URL,
        intendedDestinationURL: URL,
        rawFilename: String,
        in directory: URL,
        policy: ZmodemSecurityPolicy
    ) throws -> URL {
        // Always apply macOS Gatekeeper quarantine and strip execute bits before exposing file in Downloads.
        _ = chmod(stagingURL.path, 0o644)
        _ = SecurityHardeningHelpers.applyQuarantine(to: stagingURL, agentName: "AetherTerm")

        if policy.allowOverwrite {
            if Darwin.rename(stagingURL.path, intendedDestinationURL.path) == 0 {
                return intendedDestinationURL
            }
            let reason = String(cString: strerror(errno))
            throw ZmodemError.ioError("Failed to finalize '\(intendedDestinationURL.lastPathComponent)': \(reason)")
        }

        // Non-overwrite mode: use atomic link(2) + unlink(2) so an existing destination is never clobbered.
        var candidate = intendedDestinationURL
        for attempt in 0..<8 {
            if Darwin.link(stagingURL.path, candidate.path) == 0 {
                _ = Darwin.unlink(stagingURL.path)
                return candidate
            }
            if errno == EEXIST, attempt < 7 {
                candidate = try ZmodemPathSanitizer.resolveUniqueDestinationURL(
                    filename: rawFilename,
                    in: directory,
                    policy: policy
                )
                continue
            }
            let reason = String(cString: strerror(errno))
            throw ZmodemError.ioError("Failed to finalize '\(candidate.lastPathComponent)': \(reason)")
        }
        throw ZmodemError.ioError("Failed to finalize '\(intendedDestinationURL.lastPathComponent)': destination collision")
    }

    private static func openExclusiveFileForWrite(at url: URL, allowOverwrite: Bool) throws -> FileHandle {
        let flags: Int32 = allowOverwrite
            ? (O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC | O_NOFOLLOW)
            : (O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW)
        let fd = open(url.path, flags, S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH)
        guard fd >= 0 else {
            let reason = String(cString: strerror(errno))
            throw ZmodemError.ioError("Failed to open destination file '\(url.lastPathComponent)': \(reason)")
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private static func throughput(bytes: UInt64, since start: Date) -> Double {
        let elapsed = max(0.001, Date().timeIntervalSince(start))
        return Double(bytes) / elapsed
    }
}
