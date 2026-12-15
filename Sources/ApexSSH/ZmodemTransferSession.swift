import Foundation
import os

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
public final class ZmodemTransferSession: Sendable {
    private enum Mode {
        case idle
        case awaitingFiles(remoteHeader: ZmodemHeader)
        case receiving(ReceiveContext)
        case sending(SendContext)
    }

    private struct ReceiveContext {
        enum SubpacketTarget {
            case zsinit
            case zfile
            case zdata(offsetMatches: Bool)
        }

        struct ActiveFile {
            let filename: String
            let destinationURL: URL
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
        var useCRC32: Bool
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

    public let downloadDirectory: URL
    public let securityPolicy: ZmodemSecurityPolicy
    public let chunkSize: Int
    public let preferCRC32: Bool

    private let onSendBytes: @Sendable (Data) -> Void
    private let onPassthroughBytes: (@Sendable (Data) -> Void)?
    private let onProgress: (@Sendable (ZmodemTransferProgress) -> Void)?
    private let onSendRequested: (@Sendable (ZmodemHeader) -> Void)?
    private let state: OSAllocatedUnfairLock<InternalState>

    private static let maxConsecutiveErrors = 10

    public init(
        downloadDirectory: URL,
        securityPolicy: ZmodemSecurityPolicy = .default,
        chunkSize: Int = 1024,
        preferCRC32: Bool = true,
        onSendBytes: @escaping @Sendable (Data) -> Void,
        onPassthroughBytes: (@Sendable (Data) -> Void)? = nil,
        onProgress: (@Sendable (ZmodemTransferProgress) -> Void)? = nil,
        onSendRequested: (@Sendable (ZmodemHeader) -> Void)? = nil
    ) {
        self.downloadDirectory = downloadDirectory
        self.securityPolicy = securityPolicy
        self.chunkSize = min(8192, max(256, chunkSize))
        self.preferCRC32 = preferCRC32
        self.onSendBytes = onSendBytes
        self.onPassthroughBytes = onPassthroughBytes
        self.onProgress = onProgress
        self.onSendRequested = onSendRequested
        self.state = OSAllocatedUnfairLock(
            initialState: InternalState(
                decoder: ZmodemFrameDecoder(maxSubpacketBytes: securityPolicy.maxSubpacketBytes)
            )
        )
    }

    public var currentProgress: ZmodemTransferProgress {
        state.withLock { $0.lastProgress }
    }

    public var isActive: Bool {
        state.withLock { state in
            switch state.mode {
            case .idle:
                return false
            case .awaitingFiles, .receiving, .sending:
                return true
            }
        }
    }

    public var hasPendingDetectorBytes: Bool {
        state.withLock { $0.detector.hasPendingBytes }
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
            pendingSendRequest: ZmodemHeader?
        ) = state.withLock { s in
            var pendingOutgoing: [Data] = []
            var pendingProgress: [ZmodemTransferProgress] = []
            var pendingSendRequest: ZmodemHeader?
            var passthrough = Data()
            var remainingToProcess = data

            while !remainingToProcess.isEmpty {
                switch s.mode {
                case .idle:
                    if s.pendingCancelTailCAN > 0 || s.pendingCancelTailBS > 0 {
                        let bytes = Array(remainingToProcess)
                        var idx = 0
                        while idx < bytes.count && s.pendingCancelTailCAN > 0 && bytes[idx] == ZmodemConstants.zdle {
                            idx += 1
                            s.pendingCancelTailCAN -= 1
                        }
                        while idx < bytes.count && s.pendingCancelTailBS > 0 && bytes[idx] == ZmodemConstants.bs {
                            s.pendingCancelTailCAN = 0
                            idx += 1
                            s.pendingCancelTailBS -= 1
                        }
                        if idx < bytes.count {
                            s.pendingCancelTailCAN = 0
                            s.pendingCancelTailBS = 0
                            remainingToProcess = Data(bytes[idx...])
                        } else {
                            remainingToProcess = Data()
                            continue
                        }
                    }

                    let scan = s.detector.consume(remainingToProcess)
                    if !scan.passthroughData.isEmpty {
                        passthrough.append(scan.passthroughData)
                    }
                    remainingToProcess = Data()

                    if let trigger = scan.detectedTrigger {
                        switch trigger {
                        case .receiveReady:
                            s.decoder.reset()
                            s.mode = .receiving(ReceiveContext())
                            let progress = ZmodemTransferProgress(
                                direction: .receive,
                                phase: .handshaking
                            )
                            s.lastProgress = progress
                            pendingProgress.append(progress)
                            remainingToProcess = scan.remainingZmodemData

                        case .sendRequested(let remoteHeader):
                            if !s.queuedSendFiles.isEmpty {
                                let files = s.queuedSendFiles
                                s.queuedSendFiles.removeAll()
                                beginSendingLocked(
                                    &s,
                                    files: files,
                                    remoteHeader: remoteHeader,
                                    outgoing: &pendingOutgoing,
                                    progressOut: &pendingProgress
                                )
                            } else {
                                s.mode = .awaitingFiles(remoteHeader: remoteHeader)
                                let progress = ZmodemTransferProgress(
                                    direction: .send,
                                    phase: .awaitingFiles
                                )
                                s.lastProgress = progress
                                pendingProgress.append(progress)
                                pendingSendRequest = remoteHeader
                            }

                        case .cancelled:
                            let progress = ZmodemTransferProgress(
                                direction: s.lastProgress.direction,
                                phase: .cancelled,
                                completedFiles: s.lastProgress.completedFiles,
                                errorMessage: ZmodemError.cancelled.localizedDescription
                            )
                            s.lastProgress = progress
                            pendingProgress.append(progress)
                            remainingToProcess = scan.remainingZmodemData
                        }
                    }

                case .awaitingFiles:
                    // Ignore terminal echo noise until caller either calls `startSending(files:)` or `cancel()`.
                    let scan = s.detector.consume(remainingToProcess)
                    if !scan.passthroughData.isEmpty {
                        passthrough.append(scan.passthroughData)
                    }
                    if case .cancelled = scan.detectedTrigger {
                        s.mode = .idle
                        let progress = ZmodemTransferProgress(
                            direction: .send,
                            phase: .cancelled,
                            errorMessage: ZmodemError.cancelled.localizedDescription
                        )
                        s.lastProgress = progress
                        pendingProgress.append(progress)
                    }
                    remainingToProcess = Data()

                case .receiving, .sending:
                    let chunkBytes = Array(remainingToProcess)
                    remainingToProcess = Data()

                    for idx in chunkBytes.indices {
                        let events = s.decoder.consume(Data([chunkBytes[idx]]))
                        for event in events {
                            switch s.mode {
                            case .receiving:
                                handleReceiveEventLocked(
                                    &s,
                                    event: event,
                                    outgoing: &pendingOutgoing,
                                    progressOut: &pendingProgress
                                )
                            case .sending:
                                handleSendEventLocked(
                                    &s,
                                    event: event,
                                    outgoing: &pendingOutgoing,
                                    progressOut: &pendingProgress
                                )
                            case .idle, .awaitingFiles:
                                break
                            }
                        }

                        // If session returned to idle mid-packet (e.g. after "OO" or cancel),
                        // consume any trailing abort CAN/BS bytes (even across packet splits),
                        // then pass remaining bytes back through the idle detector.
                        if case .idle = s.mode {
                            if case .cancelled = s.lastProgress.phase {
                                s.pendingCancelTailCAN = 5
                                s.pendingCancelTailBS = 5
                            }
                            let nextIndex = chunkBytes.index(after: idx)
                            if nextIndex < chunkBytes.endIndex {
                                remainingToProcess = Data(chunkBytes[nextIndex...])
                            }
                            break
                        }
                    }
                }
            }

            return (passthrough, pendingOutgoing, pendingProgress, pendingSendRequest)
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

        return result.passthrough
    }

    /// Flushes any held ambiguous idle bytes (e.g. trailing `*` or `r`) to terminal passthrough.
    @discardableResult
    public func flushIdlePassthrough() -> Data {
        let flushed = state.withLock { s -> Data in
            guard case .idle = s.mode else { return Data() }
            return s.detector.flushIdlePending()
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

        let result: (pendingOutgoing: [Data], pendingProgress: [ZmodemTransferProgress]) = state.withLock { s in
            var pendingOutgoing: [Data] = []
            var pendingProgress: [ZmodemTransferProgress] = []

            switch s.mode {
            case .awaitingFiles(let remoteHeader):
                beginSendingLocked(
                    &s,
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
                    s.decoder.reset()
                    s.detector.reset()
                    s.mode = .sending(ctx)
                    let progress = ZmodemTransferProgress(
                        direction: .send,
                        phase: .handshaking,
                        currentFileIndex: 0,
                        totalFiles: validFiles.count,
                        bytesTransferred: 0,
                        totalBytes: totalBytes
                    )
                    s.lastProgress = progress
                    pendingProgress.append(progress)
                    pendingOutgoing.append(ZmodemHeader(encoding: .hex, type: .zrqinit).encode())
                } else {
                    s.queuedSendFiles = validFiles
                }
            case .receiving, .sending:
                s.queuedSendFiles = validFiles
            }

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
    public func cancel() {
        let result: (shouldSendCancel: Bool, progressToEmit: ZmodemTransferProgress?) = state.withLock { s in
            var progressToEmit: ZmodemTransferProgress?
            var shouldSendCancel = false

            switch s.mode {
            case .idle:
                s.queuedSendFiles.removeAll()
                s.detector.reset()
                s.decoder.reset()
            case .awaitingFiles:
                shouldSendCancel = true
                s.queuedSendFiles.removeAll()
                s.mode = .idle
                s.detector.reset()
                s.decoder.reset()
                let progress = ZmodemTransferProgress(
                    direction: .send,
                    phase: .cancelled,
                    errorMessage: ZmodemError.cancelled.localizedDescription
                )
                s.lastProgress = progress
                progressToEmit = progress
            case .receiving(var ctx):
                shouldSendCancel = true
                try? ctx.activeFile?.fileHandle.close()
                ctx.activeFile = nil
                s.mode = .idle
                s.detector.reset()
                s.decoder.reset()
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
                progressToEmit = progress
            case .sending(var ctx):
                shouldSendCancel = true
                try? ctx.currentHandle?.close()
                ctx.currentHandle = nil
                s.queuedSendFiles.removeAll()
                s.mode = .idle
                s.detector.reset()
                s.decoder.reset()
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
                progressToEmit = progress
            }

            return (shouldSendCancel, progressToEmit)
        }

        if result.shouldSendCancel {
            onSendBytes(ZmodemConstants.cancelSequence)
        }
        if let progressToEmit = result.progressToEmit {
            onProgress?(progressToEmit)
        }
    }

    /// Resets session state back to idle without sending abort bytes.
    public func reset() {
        state.withLock { s in
            switch s.mode {
            case .receiving(var ctx):
                try? ctx.activeFile?.fileHandle.close()
                ctx.activeFile = nil
            case .sending(var ctx):
                try? ctx.currentHandle?.close()
                ctx.currentHandle = nil
            case .idle, .awaitingFiles:
                break
            }
            s.mode = .idle
            s.detector.reset()
            s.decoder.reset()
            s.queuedSendFiles.removeAll()
            s.lastProgress = ZmodemTransferProgress(direction: .receive, phase: .idle)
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
                try? ctx.activeFile?.fileHandle.close()
                ctx.activeFile = nil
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
                }
                ctx.expectingSubpacketFor = .zdata(offsetMatches: offsetMatches)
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

                try? active.fileHandle.synchronize()
                try? active.fileHandle.close()
                let finished = ZmodemCompletedFile(
                    filename: active.filename,
                    localURL: active.destinationURL,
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

            case .zfin:
                try? ctx.activeFile?.fileHandle.close()
                ctx.activeFile = nil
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
                    let handle = try Self.openExclusiveFileForWrite(at: destinationURL, allowOverwrite: securityPolicy.allowOverwrite)
                    let safeName = destinationURL.lastPathComponent
                    ctx.activeFile = ReceiveContext.ActiveFile(
                        filename: safeName,
                        destinationURL: destinationURL,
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
                    let destination = active.destinationURL
                    try? active.fileHandle.close()
                    try? FileManager.default.removeItem(at: destination)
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
            try? ctx.activeFile?.fileHandle.close()
            ctx.activeFile = nil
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
        try? ctx.activeFile?.fileHandle.close()
        ctx.activeFile = nil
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
        try? ctx.activeFile?.fileHandle.close()
        ctx.activeFile = nil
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
                    sendDataFromLocked(&s, ctx: &ctx, offset: ctx.currentOffset, outgoing: &outgoing, progressOut: &progressOut)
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
            var frame = zfileHeader.encode()
            frame.append(
                ZmodemEscaping.encodeDataSubpacket(
                    info.encodeSubpacketPayload(),
                    end: .zcrcw,
                    useCRC32: ctx.useCRC32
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
                ).encode()
            )
            s.mode = .sending(ctx)
            return
        }

        do {
            try handle.seek(toOffset: offset)
            ctx.currentOffset = offset

            var packet = ZmodemHeader(
                encoding: encoding,
                type: .zdata,
                position: UInt32(truncatingIfNeeded: offset)
            ).encode()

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
                        useCRC32: ctx.useCRC32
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
                    ).encode()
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
        for url in files {
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
                throw ZmodemError.ioError("File does not exist or is a directory: \(url.path)")
            }
            _ = try ZmodemPathSanitizer.sanitizeFilename(url.lastPathComponent, policy: securityPolicy)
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
