import Foundation

// MARK: - ZMODEM Protocol Constants

public enum ZmodemConstants {
    public static let zpad: UInt8 = 0x2A    // '*'
    public static let zdle: UInt8 = 0x18    // Ctrl-X / CAN
    public static let zdlee: UInt8 = 0x58   // ZDLE ^ 0x40
    public static let zbin: UInt8 = 0x41    // 'A' - 16-bit CRC binary header
    public static let zhex: UInt8 = 0x42    // 'B' - 16-bit CRC hex header
    public static let zbin32: UInt8 = 0x43  // 'C' - 32-bit CRC binary header

    // Data subpacket frame ends (preceded by ZDLE)
    public static let zcrce: UInt8 = 0x68   // 'h' - CRC next, frame ends, header follows
    public static let zcrcg: UInt8 = 0x69   // 'i' - CRC next, frame continues nonstop
    public static let zcrcq: UInt8 = 0x6A   // 'j' - CRC next, frame continues, ZACK expected
    public static let zcrcw: UInt8 = 0x6B   // 'k' - CRC next, ZACK expected, frame ends
    public static let zrub0: UInt8 = 0x6C   // 'l' - translate to 0x7F
    public static let zrub1: UInt8 = 0x6D   // 'm' - translate to 0xFF

    // Flow control & line endings
    public static let xon: UInt8 = 0x11
    public static let xoff: UInt8 = 0x13
    public static let cr: UInt8 = 0x0D
    public static let lf: UInt8 = 0x0A
    public static let bs: UInt8 = 0x08

    /// Standard ZMODEM abort sequence: 5x CAN (0x18) followed by 5x BS (0x08).
    public static let cancelSequence = Data([
        0x18, 0x18, 0x18, 0x18, 0x18,
        0x08, 0x08, 0x08, 0x08, 0x08
    ])

    /// Session termination acknowledgement ("OO").
    public static let overAndOut = Data([0x4F, 0x4F])
}

// MARK: - Frame & Capability Types

public enum ZmodemFrameEncoding: String, Sendable, Equatable, Hashable {
    case hex
    case bin16
    case bin32
}

public enum ZmodemFrameType: UInt8, Sendable, Equatable, Hashable, CaseIterable {
    case zrqinit = 0
    case zrinit = 1
    case zsinit = 2
    case zack = 3
    case zfile = 4
    case zskip = 5
    case znak = 6
    case zabort = 7
    case zfin = 8
    case zrpos = 9
    case zdata = 10
    case zeof = 11
    case zerr = 12
    case zcrc = 13
    case zchallenge = 14
    case zcompl = 15
    case zcan = 16
    case zfreecnt = 17
    case zcommand = 18
    case zstderr = 19
}

public enum ZmodemSubpacketEnd: UInt8, Sendable, Equatable, Hashable {
    case zcrce = 0x68
    case zcrcg = 0x69
    case zcrcq = 0x6A
    case zcrcw = 0x6B

    public var frameContinues: Bool {
        switch self {
        case .zcrcg, .zcrcq:
            return true
        case .zcrce, .zcrcw:
            return false
        }
    }

    public var expectsAck: Bool {
        switch self {
        case .zcrcq, .zcrcw:
            return true
        case .zcrce, .zcrcg:
            return false
        }
    }
}

public struct ZmodemCapabilityFlags: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let canFullDuplex = ZmodemCapabilityFlags(rawValue: 0x01)
    public static let canOverlapIO = ZmodemCapabilityFlags(rawValue: 0x02)
    public static let canBreak = ZmodemCapabilityFlags(rawValue: 0x04)
    public static let canDecrypt = ZmodemCapabilityFlags(rawValue: 0x08)
    public static let canLZW = ZmodemCapabilityFlags(rawValue: 0x10)
    public static let canFC32 = ZmodemCapabilityFlags(rawValue: 0x20)
    public static let escapeControl = ZmodemCapabilityFlags(rawValue: 0x40)
    public static let escape8Bit = ZmodemCapabilityFlags(rawValue: 0x80)
}

// MARK: - CRC-16 (XMODEM) & CRC-32 (IEEE 802.3)

public enum ZmodemCRC {
    private static let crc16Table: [UInt16] = {
        (0..<256).map { index -> UInt16 in
            var crc = UInt16(index) << 8
            for _ in 0..<8 {
                if (crc & 0x8000) != 0 {
                    crc = (crc << 1) ^ 0x1021
                } else {
                    crc <<= 1
                }
            }
            return crc
        }
    }()

    private static let crc32Table: [UInt32] = {
        (0..<256).map { index -> UInt32 in
            var crc = UInt32(index)
            for _ in 0..<8 {
                if (crc & 1) != 0 {
                    crc = (crc >> 1) ^ 0xEDB8_8320
                } else {
                    crc >>= 1
                }
            }
            return crc
        }
    }()

    /// Computes standard XMODEM CRC-16 (polynomial 0x1021, initial 0x0000, no final XOR).
    public static func crc16(_ bytes: some Sequence<UInt8>, initial: UInt16 = 0) -> UInt16 {
        var crc = initial
        for byte in bytes {
            let tableIndex = Int(((crc >> 8) ^ UInt16(byte)) & 0xFF)
            crc = (crc << 8) ^ crc16Table[tableIndex]
        }
        return crc
    }

    /// Computes standard ZMODEM / IEEE 802.3 CRC-32 (polynomial 0xEDB88320, initial 0xFFFFFFFF, final ~).
    public static func crc32(_ bytes: some Sequence<UInt8>) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            let tableIndex = Int((crc ^ UInt32(byte)) & 0xFF)
            crc = (crc >> 8) ^ crc32Table[tableIndex]
        }
        return ~crc
    }

    /// Computes incremental CRC-32 over raw payload bytes followed by a subpacket end marker.
    public static func crc32Subpacket(_ payload: some Sequence<UInt8>, end: UInt8) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in payload {
            let tableIndex = Int((crc ^ UInt32(byte)) & 0xFF)
            crc = (crc >> 8) ^ crc32Table[tableIndex]
        }
        let endIndex = Int((crc ^ UInt32(end)) & 0xFF)
        crc = (crc >> 8) ^ crc32Table[endIndex]
        return ~crc
    }
}

// MARK: - ZDLE Escaping & Subpacket Encoding

public enum ZmodemEscaping {
    /// Determines whether a byte requires ZDLE escaping on the wire.
    public static func needsEscape(
        _ byte: UInt8,
        previousByte: UInt8? = nil,
        escapeControlChars: Bool = false
    ) -> Bool {
        switch byte {
        case ZmodemConstants.zdle,
             0x10, 0x90,
             0x11, 0x91,
             0x13, 0x93:
            return true
        case 0x0D, 0x8D:
            if let prev = previousByte, (prev & 0x7F) == 0x40 {
                return true
            }
            return escapeControlChars
        case 0x7F, 0xFF:
            return escapeControlChars
        default:
            if escapeControlChars && (byte & 0x60) == 0 {
                return true
            }
            return false
        }
    }

    /// Encodes a byte sequence with ZDLE escaping.
    public static func encode(_ data: Data, escapeControlChars: Bool = false) -> Data {
        var output = Data()
        output.reserveCapacity(data.count + data.count / 16)
        var previous: UInt8?

        for byte in data {
            if needsEscape(byte, previousByte: previous, escapeControlChars: escapeControlChars) {
                if byte == 0x7F {
                    output.append(ZmodemConstants.zdle)
                    output.append(ZmodemConstants.zrub0)
                } else if byte == 0xFF {
                    output.append(ZmodemConstants.zdle)
                    output.append(ZmodemConstants.zrub1)
                } else {
                    output.append(ZmodemConstants.zdle)
                    output.append(byte ^ 0x40)
                }
            } else {
                output.append(byte)
            }
            previous = byte
        }

        return output
    }

    /// Encodes a data subpacket (ZDLE-escaped payload + ZDLE + frame end + ZDLE-escaped CRC-16/32).
    public static func encodeDataSubpacket(
        _ payload: Data,
        end: ZmodemSubpacketEnd,
        useCRC32: Bool,
        escapeControlChars: Bool = false
    ) -> Data {
        var output = encode(payload, escapeControlChars: escapeControlChars)
        output.append(ZmodemConstants.zdle)
        output.append(end.rawValue)

        if useCRC32 {
            let crc = ZmodemCRC.crc32Subpacket(payload, end: end.rawValue)
            let crcBytes = Data([
                UInt8(crc & 0xFF),
                UInt8((crc >> 8) & 0xFF),
                UInt8((crc >> 16) & 0xFF),
                UInt8((crc >> 24) & 0xFF)
            ])
            output.append(encode(crcBytes, escapeControlChars: escapeControlChars))
        } else {
            let crc = ZmodemCRC.crc16(payload + [end.rawValue])
            let crcBytes = Data([
                UInt8((crc >> 8) & 0xFF),
                UInt8(crc & 0xFF)
            ])
            output.append(encode(crcBytes, escapeControlChars: escapeControlChars))
        }

        return output
    }
}

// MARK: - ZMODEM Header

public struct ZmodemHeader: Sendable, Equatable {
    public let encoding: ZmodemFrameEncoding
    public let type: ZmodemFrameType
    public let p0: UInt8
    public let p1: UInt8
    public let p2: UInt8
    public let p3: UInt8

    public init(
        encoding: ZmodemFrameEncoding,
        type: ZmodemFrameType,
        p0: UInt8 = 0,
        p1: UInt8 = 0,
        p2: UInt8 = 0,
        p3: UInt8 = 0
    ) {
        self.encoding = encoding
        self.type = type
        self.p0 = p0
        self.p1 = p1
        self.p2 = p2
        self.p3 = p3
    }

    public init(encoding: ZmodemFrameEncoding, type: ZmodemFrameType, position: UInt32) {
        self.encoding = encoding
        self.type = type
        self.p0 = UInt8(position & 0xFF)
        self.p1 = UInt8((position >> 8) & 0xFF)
        self.p2 = UInt8((position >> 16) & 0xFF)
        self.p3 = UInt8((position >> 24) & 0xFF)
    }

    public init(
        encoding: ZmodemFrameEncoding = .hex,
        type: ZmodemFrameType,
        bufferSize: UInt16,
        capabilities: ZmodemCapabilityFlags
    ) {
        self.encoding = encoding
        self.type = type
        self.p0 = UInt8(bufferSize & 0xFF)
        self.p1 = UInt8((bufferSize >> 8) & 0xFF)
        self.p2 = 0
        self.p3 = capabilities.rawValue
    }

    public var position: UInt32 {
        UInt32(p0)
            | (UInt32(p1) << 8)
            | (UInt32(p2) << 16)
            | (UInt32(p3) << 24)
    }

    public var bufferSize: UInt16 {
        UInt16(p0) | (UInt16(p1) << 8)
    }

    public var capabilities: ZmodemCapabilityFlags {
        ZmodemCapabilityFlags(rawValue: p3)
    }

    public func encode(escapeControlChars: Bool = false) -> Data {
        let headerBytes: [UInt8] = [type.rawValue, p0, p1, p2, p3]
        var output = Data()

        switch encoding {
        case .hex:
            let crc = ZmodemCRC.crc16(headerBytes)
            let raw = headerBytes + [UInt8((crc >> 8) & 0xFF), UInt8(crc & 0xFF)]
            output.append(contentsOf: [ZmodemConstants.zpad, ZmodemConstants.zpad, ZmodemConstants.zdle, ZmodemConstants.zhex])
            for byte in raw {
                output.append(Self.hexDigit(byte >> 4))
                output.append(Self.hexDigit(byte & 0x0F))
            }
            output.append(ZmodemConstants.cr)
            output.append(ZmodemConstants.lf)
            if type != .zfin && type != .zack {
                output.append(ZmodemConstants.xon)
            }

        case .bin16:
            let crc = ZmodemCRC.crc16(headerBytes)
            let raw = Data(headerBytes + [UInt8((crc >> 8) & 0xFF), UInt8(crc & 0xFF)])
            output.append(contentsOf: [ZmodemConstants.zpad, ZmodemConstants.zdle, ZmodemConstants.zbin])
            output.append(ZmodemEscaping.encode(raw, escapeControlChars: escapeControlChars))

        case .bin32:
            let crc = ZmodemCRC.crc32(headerBytes)
            let raw = Data(headerBytes + [
                UInt8(crc & 0xFF),
                UInt8((crc >> 8) & 0xFF),
                UInt8((crc >> 16) & 0xFF),
                UInt8((crc >> 24) & 0xFF)
            ])
            output.append(contentsOf: [ZmodemConstants.zpad, ZmodemConstants.zdle, ZmodemConstants.zbin32])
            output.append(ZmodemEscaping.encode(raw, escapeControlChars: escapeControlChars))
        }

        return output
    }

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    private static func hexDigit(_ nibble: UInt8) -> UInt8 {
        hexDigits[Int(nibble & 0x0F)]
    }
}

// MARK: - File Info Subpacket

public struct ZmodemFileInfo: Sendable, Equatable {
    public let rawFilename: String
    public let fileSize: UInt64?
    public let modificationTime: UInt64?
    public let mode: UInt32?
    public let filesRemaining: Int?
    public let bytesRemaining: UInt64?

    public init(
        rawFilename: String,
        fileSize: UInt64? = nil,
        modificationTime: UInt64? = nil,
        mode: UInt32? = nil,
        filesRemaining: Int? = nil,
        bytesRemaining: UInt64? = nil
    ) {
        self.rawFilename = rawFilename
        self.fileSize = fileSize
        self.modificationTime = modificationTime
        self.mode = mode
        self.filesRemaining = filesRemaining
        self.bytesRemaining = bytesRemaining
    }

    public func encodeSubpacketPayload() -> Data {
        var data = Data(rawFilename.utf8)
        data.append(0)
        var metadataParts: [String] = []
        if let fileSize {
            metadataParts.append(String(fileSize))
            let mtime = modificationTime ?? 0
            metadataParts.append(String(mtime, radix: 8))
            let fileMode = mode ?? 0o100644
            metadataParts.append(String(fileMode, radix: 8))
            metadataParts.append("0")
            if let filesRemaining {
                metadataParts.append(String(filesRemaining))
            }
            if let bytesRemaining {
                metadataParts.append(String(bytesRemaining))
            }
        }
        if !metadataParts.isEmpty {
            data.append(contentsOf: metadataParts.joined(separator: " ").utf8)
        }
        data.append(0)
        return data
    }

    public static func decodeSubpacketPayload(_ data: Data) -> ZmodemFileInfo? {
        guard let nulIndex = data.firstIndex(of: 0) else {
            return nil
        }
        let nameData = data[..<nulIndex]
        guard let filename = String(data: nameData, encoding: .utf8) else {
            return nil
        }

        let tailStart = data.index(after: nulIndex)
        var fileSize: UInt64?
        var modificationTime: UInt64?
        var mode: UInt32?
        var filesRemaining: Int?
        var bytesRemaining: UInt64?

        if tailStart < data.endIndex {
            let tailSlice = data[tailStart...]
            let endIdx = tailSlice.firstIndex(of: 0) ?? tailSlice.endIndex
            if let metaStr = String(data: data[tailStart..<endIdx], encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !metaStr.isEmpty {
                let parts = metaStr.split(whereSeparator: { $0.isWhitespace })
                if parts.count >= 1 {
                    fileSize = UInt64(parts[0])
                }
                if parts.count >= 2 {
                    modificationTime = UInt64(parts[1], radix: 8)
                }
                if parts.count >= 3 {
                    mode = UInt32(parts[2], radix: 8)
                }
                if parts.count >= 5 {
                    filesRemaining = Int(parts[4])
                }
                if parts.count >= 6 {
                    bytesRemaining = UInt64(parts[5])
                }
            }
        }

        return ZmodemFileInfo(
            rawFilename: filename,
            fileSize: fileSize,
            modificationTime: modificationTime,
            mode: mode,
            filesRemaining: filesRemaining,
            bytesRemaining: bytesRemaining
        )
    }
}

// MARK: - Security Policy, Errors & Path Sanitization

public enum ZmodemError: Error, Sendable, Equatable, LocalizedError {
    case invalidFilename(String)
    case pathTraversalRejected(String)
    case fileTooLarge(filename: String, size: UInt64, maxAllowed: UInt64)
    case invalidCRC
    case malformedFrame(String)
    case subpacketTooLarge(Int)
    case unexpectedFrame(ZmodemFrameType)
    case cancelled
    case ioError(String)

    public var errorDescription: String? {
        switch self {
        case .invalidFilename(let name):
            return "Invalid ZMODEM filename: \(name)"
        case .pathTraversalRejected(let name):
            return "Path traversal rejected in ZMODEM filename: \(name)"
        case .fileTooLarge(let filename, let size, let maxAllowed):
            return "File '\(filename)' (\(size) bytes) exceeds maximum allowed size (\(maxAllowed) bytes)"
        case .invalidCRC:
            return "ZMODEM CRC verification failed"
        case .malformedFrame(let reason):
            return "Malformed ZMODEM frame: \(reason)"
        case .subpacketTooLarge(let count):
            return "ZMODEM data subpacket exceeds size limit (\(count) bytes)"
        case .unexpectedFrame(let type):
            return "Unexpected ZMODEM frame: \(type)"
        case .cancelled:
            return "ZMODEM transfer cancelled"
        case .ioError(let message):
            return "ZMODEM I/O error: \(message)"
        }
    }
}

public struct ZmodemSecurityPolicy: Sendable, Equatable {
    public let maxFileSizeBytes: UInt64
    public let maxSubpacketBytes: Int
    public let allowOverwrite: Bool
    public let rejectPathTraversal: Bool
    public let maxFilenameLength: Int

    public static let `default` = ZmodemSecurityPolicy()

    public init(
        maxFileSizeBytes: UInt64 = 512 * 1024 * 1024,
        maxSubpacketBytes: Int = 128 * 1024,
        allowOverwrite: Bool = false,
        rejectPathTraversal: Bool = true,
        maxFilenameLength: Int = 255
    ) {
        self.maxFileSizeBytes = maxFileSizeBytes
        self.maxSubpacketBytes = max(1024, maxSubpacketBytes)
        self.allowOverwrite = allowOverwrite
        self.rejectPathTraversal = rejectPathTraversal
        self.maxFilenameLength = max(1, maxFilenameLength)
    }
}

public enum ZmodemPathSanitizer {
    /// Sanitizes an incoming ZMODEM filename, blocking traversal attempts (`..`, absolute paths),
    /// stripping directory prefixes to basename only, and rejecting empty / `.` / `..` / control chars.
    public static func sanitizeFilename(
        _ rawName: String,
        policy: ZmodemSecurityPolicy = .default
    ) throws -> String {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ZmodemError.invalidFilename(rawName)
        }

        // Reject NUL or any ASCII control characters.
        for scalar in trimmed.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F {
                throw ZmodemError.invalidFilename(rawName)
            }
        }

        if policy.rejectPathTraversal {
            if trimmed.hasPrefix("/") || trimmed.hasPrefix("\\") || trimmed.hasPrefix("~") {
                throw ZmodemError.pathTraversalRejected(rawName)
            }
            // Reject Windows drive-letter paths such as `C:\foo` or `C:/foo`.
            if trimmed.count >= 2 {
                let first = trimmed[trimmed.startIndex]
                let second = trimmed[trimmed.index(after: trimmed.startIndex)]
                if first.isASCII && first.isLetter && second == ":" {
                    throw ZmodemError.pathTraversalRejected(rawName)
                }
            }
        }

        let segments = trimmed
            .split(whereSeparator: { $0 == "/" || $0 == "\\" })
            .map(String.init)

        if policy.rejectPathTraversal && segments.contains("..") {
            throw ZmodemError.pathTraversalRejected(rawName)
        }

        let filtered = segments.filter { !$0.isEmpty && $0 != "." }
        guard let basename = filtered.last,
              !basename.isEmpty,
              basename != ".",
              basename != ".." else {
            throw ZmodemError.invalidFilename(rawName)
        }

        guard basename.utf8.count <= policy.maxFilenameLength else {
            throw ZmodemError.invalidFilename(rawName)
        }

        return basename
    }

    /// Resolves a safe local destination URL inside `directory`, appending ` (1)`, ` (2)`, etc.
    /// when `policy.allowOverwrite` is false and a file with the target name already exists.
    public static func resolveUniqueDestinationURL(
        filename rawName: String,
        in directory: URL,
        policy: ZmodemSecurityPolicy = .default,
        fileManager: FileManager = .default
    ) throws -> URL {
        let safeName = try sanitizeFilename(rawName, policy: policy)
        let baseURL = directory.standardizedFileURL

        func isContained(_ candidate: URL) -> Bool {
            let stdPath = candidate.standardizedFileURL.path
            let basePath = baseURL.path
            if basePath == "/" {
                return stdPath.hasPrefix("/") && stdPath != "/"
            }
            return stdPath.hasPrefix(basePath + "/")
        }

        let initialCandidate = baseURL.appendingPathComponent(safeName, isDirectory: false)
        guard isContained(initialCandidate) else {
            throw ZmodemError.pathTraversalRejected(rawName)
        }

        if policy.allowOverwrite || !fileManager.fileExists(atPath: initialCandidate.path) {
            return initialCandidate
        }

        let (stem, ext) = splitStemAndExtension(safeName)
        for index in 1...10_000 {
            let suffixedName = ext.isEmpty ? "\(stem) (\(index))" : "\(stem) (\(index)).\(ext)"
            let candidate = baseURL.appendingPathComponent(suffixedName, isDirectory: false)
            guard isContained(candidate) else {
                throw ZmodemError.pathTraversalRejected(rawName)
            }
            if !fileManager.fileExists(atPath: candidate.path) {
                return candidate
            }
        }

        throw ZmodemError.ioError("Unable to allocate unique filename for \(safeName)")
    }

    private static func splitStemAndExtension(_ filename: String) -> (stem: String, ext: String) {
        if filename.hasPrefix(".") && !filename.dropFirst().contains(".") {
            return (filename, "")
        }
        guard let dotIndex = filename.lastIndex(of: "."), dotIndex != filename.startIndex else {
            return (filename, "")
        }
        let stem = String(filename[..<dotIndex])
        let ext = String(filename[filename.index(after: dotIndex)...])
        return (stem, ext)
    }
}

// MARK: - Incremental Frame & Subpacket Decoder

public enum ZmodemDecoderEvent: Sendable, Equatable {
    case header(ZmodemHeader)
    case dataSubpacket(payload: Data, end: ZmodemSubpacketEnd)
    case cancel
    case overAndOut
    case error(ZmodemError)
}

public struct ZmodemFrameDecoder: Sendable {
    private enum State: Sendable {
        case scanningHeader
        case sawZPAD
        case afterZPADZDLE
        case readingHex(buffer: [UInt8])
        case expectingHexLF(header: ZmodemHeader)
        case readingBinary(useCRC32: Bool, decoded: [UInt8], afterZDLE: Bool)
        case readingSubpacket(useCRC32: Bool, payload: Data, afterZDLE: Bool)
        case readingSubpacketCRC(
            useCRC32: Bool,
            payload: Data,
            end: ZmodemSubpacketEnd,
            crcBytes: [UInt8],
            afterZDLE: Bool
        )
    }

    private var state: State = .scanningHeader
    private var consecutiveCanCount: Int = 0
    private var expectingOO: Bool = false
    private var ooOSeenCount: Int = 0
    private let maxSubpacketBytes: Int

    public init(maxSubpacketBytes: Int = ZmodemSecurityPolicy.default.maxSubpacketBytes) {
        self.maxSubpacketBytes = max(1024, maxSubpacketBytes)
    }

    public mutating func reset() {
        state = .scanningHeader
        consecutiveCanCount = 0
        expectingOO = false
        ooOSeenCount = 0
    }

    /// Switches decoder into data subpacket mode after receiving `ZFILE`, `ZSINIT`, or `ZDATA`.
    public mutating func expectDataSubpacket(useCRC32: Bool) {
        state = .readingSubpacket(useCRC32: useCRC32, payload: Data(), afterZDLE: false)
    }

    /// Enables detection of `"OO"` termination sequence following `ZFIN`.
    public mutating func expectOverAndOut() {
        expectingOO = true
        ooOSeenCount = 0
    }

    /// Consumes raw incoming bytes and returns decoded ZMODEM events in stream order.
    public mutating func consume(_ data: Data) -> [ZmodemDecoderEvent] {
        guard !data.isEmpty else { return [] }
        var events: [ZmodemDecoderEvent] = []
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var index = 0
            while index < bytes.count {
                let step = consumeNextEvent(in: bytes, from: index)
                if let event = step.event {
                    events.append(event)
                }
                if step.nextIndex <= index {
                    break
                }
                index = step.nextIndex
            }
        }
        return events
    }

    /// Batch-decodes a contiguous byte buffer starting at `startIndex`, returning as soon as
    /// one complete ZMODEM event is decoded or the buffer slice is exhausted.
    public mutating func consumeNextEvent(
        in bytes: UnsafeBufferPointer<UInt8>,
        from startIndex: Int
    ) -> (event: ZmodemDecoderEvent?, nextIndex: Int) {
        var index = startIndex

        while index < bytes.count {
            let byte = bytes[index]
            index += 1

            // Track 5x consecutive CAN (0x18) anywhere in stream.
            if byte == ZmodemConstants.zdle {
                consecutiveCanCount += 1
                if consecutiveCanCount >= 5 {
                    state = .scanningHeader
                    consecutiveCanCount = 0
                    expectingOO = false
                    ooOSeenCount = 0
                    return (.cancel, index)
                }
            } else {
                consecutiveCanCount = 0
            }

            if expectingOO {
                if case .scanningHeader = state {
                    if byte == 0x4F { // 'O'
                        ooOSeenCount += 1
                        if ooOSeenCount >= 2 {
                            expectingOO = false
                            ooOSeenCount = 0
                            return (.overAndOut, index)
                        }
                        continue
                    } else if byte == ZmodemConstants.cr || byte == ZmodemConstants.lf || byte == ZmodemConstants.xon {
                        continue
                    } else {
                        ooOSeenCount = 0
                    }
                }
            }

            switch state {
            case .scanningHeader:
                if byte == ZmodemConstants.zpad {
                    state = .sawZPAD
                }

            case .sawZPAD:
                if byte == ZmodemConstants.zpad {
                    // Additional ZPADs are permitted.
                    continue
                } else if byte == ZmodemConstants.zdle {
                    state = .afterZPADZDLE
                } else {
                    state = .scanningHeader
                }

            case .afterZPADZDLE:
                switch byte {
                case ZmodemConstants.zhex:
                    state = .readingHex(buffer: [])
                case ZmodemConstants.zbin:
                    state = .readingBinary(useCRC32: false, decoded: [], afterZDLE: false)
                case ZmodemConstants.zbin32:
                    state = .readingBinary(useCRC32: true, decoded: [], afterZDLE: false)
                case ZmodemConstants.zpad:
                    state = .sawZPAD
                default:
                    state = .scanningHeader
                    return (.error(.malformedFrame("Unknown header encoding byte 0x\(String(byte, radix: 16))")), index)
                }

            case .readingHex(var hexChars):
                // Ignore XON/XOFF noise inside hex stream.
                if byte == ZmodemConstants.xon || byte == ZmodemConstants.xoff {
                    continue
                }
                guard let nibble = Self.parseHexNibble(byte) else {
                    state = .scanningHeader
                    if byte == ZmodemConstants.zpad {
                        state = .sawZPAD
                    }
                    return (.error(.malformedFrame("Invalid hex digit in ZHEX header")), index)
                }
                hexChars.append(nibble)
                if hexChars.count < 14 {
                    state = .readingHex(buffer: hexChars)
                } else {
                    var raw: [UInt8] = []
                    raw.reserveCapacity(7)
                    for pair in 0..<7 {
                        raw.append((hexChars[pair * 2] << 4) | hexChars[pair * 2 + 1])
                    }
                    let payload = Array(raw.prefix(5))
                    let receivedCRC = (UInt16(raw[5]) << 8) | UInt16(raw[6])
                    let expectedCRC = ZmodemCRC.crc16(payload)
                    guard receivedCRC == expectedCRC else {
                        state = .scanningHeader
                        return (.error(.invalidCRC), index)
                    }
                    guard let frameType = ZmodemFrameType(rawValue: payload[0]) else {
                        state = .scanningHeader
                        return (.error(.malformedFrame("Unknown frame type \(payload[0])")), index)
                    }
                    let header = ZmodemHeader(
                        encoding: .hex,
                        type: frameType,
                        p0: payload[1],
                        p1: payload[2],
                        p2: payload[3],
                        p3: payload[4]
                    )
                    state = .expectingHexLF(header: header)
                }

            case .expectingHexLF(let header):
                if byte == ZmodemConstants.cr {
                    continue
                } else if byte == ZmodemConstants.lf || byte == 0x8A {
                    state = .scanningHeader
                    return (.header(header), index)
                } else if byte == ZmodemConstants.xon {
                    state = .scanningHeader
                    return (.header(header), index)
                } else {
                    // Header was already CRC-validated; emit and replay this byte on the next call.
                    state = .scanningHeader
                    return (.header(header), index - 1)
                }

            case .readingBinary(let useCRC32, var decoded, let afterZDLE):
                if afterZDLE {
                    if Self.isFlowControlByte(byte) {
                        continue
                    }
                    if byte == ZmodemConstants.zdle {
                        // Consecutive ZDLEs stay in afterZDLE until cancel threshold triggers.
                        continue
                    }
                    guard let unescaped = Self.decodeZDLEByte(byte) else {
                        state = .scanningHeader
                        return (.error(.malformedFrame("Invalid ZDLE escape 0x\(String(byte, radix: 16)) in header")), index)
                    }
                    decoded.append(unescaped)
                } else if byte == ZmodemConstants.zdle {
                    state = .readingBinary(useCRC32: useCRC32, decoded: decoded, afterZDLE: true)
                    continue
                } else if Self.isFlowControlByte(byte) {
                    continue
                } else {
                    decoded.append(byte)
                }

                let requiredBytes = useCRC32 ? 9 : 7
                if decoded.count < requiredBytes {
                    state = .readingBinary(useCRC32: useCRC32, decoded: decoded, afterZDLE: false)
                } else {
                    let payload = Array(decoded.prefix(5))
                    let crcValid: Bool
                    if useCRC32 {
                        let receivedCRC = UInt32(decoded[5])
                            | (UInt32(decoded[6]) << 8)
                            | (UInt32(decoded[7]) << 16)
                            | (UInt32(decoded[8]) << 24)
                        crcValid = (receivedCRC == ZmodemCRC.crc32(payload))
                    } else {
                        let receivedCRC = (UInt16(decoded[5]) << 8) | UInt16(decoded[6])
                        crcValid = (receivedCRC == ZmodemCRC.crc16(payload))
                    }

                    state = .scanningHeader
                    guard crcValid else {
                        return (.error(.invalidCRC), index)
                    }
                    guard let frameType = ZmodemFrameType(rawValue: payload[0]) else {
                        return (.error(.malformedFrame("Unknown frame type \(payload[0])")), index)
                    }
                    let header = ZmodemHeader(
                        encoding: useCRC32 ? .bin32 : .bin16,
                        type: frameType,
                        p0: payload[1],
                        p1: payload[2],
                        p2: payload[3],
                        p3: payload[4]
                    )
                    return (.header(header), index)
                }

            case .readingSubpacket(let useCRC32, var payload, let afterZDLE):
                if afterZDLE {
                    if Self.isFlowControlByte(byte) {
                        continue
                    }
                    if byte == ZmodemConstants.zdle {
                        continue
                    }
                    if let end = ZmodemSubpacketEnd(rawValue: byte) {
                        state = .readingSubpacketCRC(
                            useCRC32: useCRC32,
                            payload: payload,
                            end: end,
                            crcBytes: [],
                            afterZDLE: false
                        )
                        continue
                    }
                    // Resync detection: during ZRPOS recovery, a sender aborts the in-flight subpacket
                    // and transmits a fresh header (`ZPAD ZDLE ZBIN/ZHEX/ZBIN32`). Recognize `ZDLE + A/B/C`
                    // preceded by `ZPAD` (`*`) so resync headers are never swallowed as garbage payload.
                    if payload.last == ZmodemConstants.zpad,
                       (byte == ZmodemConstants.zbin || byte == ZmodemConstants.zhex || byte == ZmodemConstants.zbin32) {
                        switch byte {
                        case ZmodemConstants.zbin:
                            state = .readingBinary(useCRC32: false, decoded: [], afterZDLE: false)
                        case ZmodemConstants.zbin32:
                            state = .readingBinary(useCRC32: true, decoded: [], afterZDLE: false)
                        default:
                            state = .readingHex(buffer: [])
                        }
                        continue
                    }
                    guard let unescaped = Self.decodeZDLEByte(byte) else {
                        state = .scanningHeader
                        return (.error(.malformedFrame("Invalid ZDLE escape 0x\(String(byte, radix: 16)) in subpacket")), index)
                    }
                    payload.append(unescaped)
                } else if byte == ZmodemConstants.zdle {
                    state = .readingSubpacket(useCRC32: useCRC32, payload: payload, afterZDLE: true)
                    continue
                } else if Self.isFlowControlByte(byte) {
                    continue
                } else {
                    payload.append(byte)
                }

                if payload.count > maxSubpacketBytes {
                    state = .scanningHeader
                    return (.error(.subpacketTooLarge(payload.count)), index)
                }

                state = .readingSubpacket(useCRC32: useCRC32, payload: payload, afterZDLE: false)

            case .readingSubpacketCRC(let useCRC32, let payload, let end, var crcBytes, let afterZDLE):
                if afterZDLE {
                    if Self.isFlowControlByte(byte) {
                        continue
                    }
                    if byte == ZmodemConstants.zdle {
                        continue
                    }
                    guard let unescaped = Self.decodeZDLEByte(byte) else {
                        state = .scanningHeader
                        return (.error(.malformedFrame("Invalid ZDLE escape in subpacket CRC")), index)
                    }
                    crcBytes.append(unescaped)
                } else if byte == ZmodemConstants.zdle {
                    state = .readingSubpacketCRC(
                        useCRC32: useCRC32,
                        payload: payload,
                        end: end,
                        crcBytes: crcBytes,
                        afterZDLE: true
                    )
                    continue
                } else if Self.isFlowControlByte(byte) {
                    continue
                } else {
                    crcBytes.append(byte)
                }

                let requiredCRCBytes = useCRC32 ? 4 : 2
                if crcBytes.count < requiredCRCBytes {
                    state = .readingSubpacketCRC(
                        useCRC32: useCRC32,
                        payload: payload,
                        end: end,
                        crcBytes: crcBytes,
                        afterZDLE: false
                    )
                } else {
                    let crcValid: Bool
                    if useCRC32 {
                        let receivedCRC = UInt32(crcBytes[0])
                            | (UInt32(crcBytes[1]) << 8)
                            | (UInt32(crcBytes[2]) << 16)
                            | (UInt32(crcBytes[3]) << 24)
                        crcValid = (receivedCRC == ZmodemCRC.crc32Subpacket(payload, end: end.rawValue))
                    } else {
                        let receivedCRC = (UInt16(crcBytes[0]) << 8) | UInt16(crcBytes[1])
                        crcValid = (receivedCRC == ZmodemCRC.crc16(payload + [end.rawValue]))
                    }

                    guard crcValid else {
                        state = .scanningHeader
                        return (.error(.invalidCRC), index)
                    }

                    if end.frameContinues {
                        state = .readingSubpacket(useCRC32: useCRC32, payload: Data(), afterZDLE: false)
                    } else {
                        state = .scanningHeader
                    }
                    return (.dataSubpacket(payload: payload, end: end), index)
                }
            }
        }

        return (nil, index)
    }

    private static func parseHexNibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: return byte - 0x30
        case 0x61...0x66: return byte - 0x61 + 10
        case 0x41...0x46: return byte - 0x41 + 10
        default: return nil
        }
    }

    private static func isFlowControlByte(_ byte: UInt8) -> Bool {
        byte == ZmodemConstants.xon || byte == 0x91 || byte == ZmodemConstants.xoff || byte == 0x93
    }

    private static func decodeZDLEByte(_ byte: UInt8) -> UInt8? {
        switch byte {
        case ZmodemConstants.zrub0:
            return 0x7F
        case ZmodemConstants.zrub1:
            return 0xFF
        default:
            guard (byte & 0x60) == 0x40 else {
                return nil
            }
            return byte ^ 0x40
        }
    }
}
