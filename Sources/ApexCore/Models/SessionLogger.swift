import Foundation
import Darwin

/// Output format for terminal session audit logging
public enum SessionLogFormat: String, CaseIterable, Codable, Sendable {
    case plainText = "纯文本 (过滤控制字符)"
    case rawAnsi   = "原始流 (保留色彩与控制符)"
}

/// Configuration options for automated session audit logging
public struct SessionLogConfig: Codable, Sendable, Equatable {
    public var autoLoggingEnabled: Bool
    public var logDirectoryPath: String
    public var format: SessionLogFormat
    public var maxFileSizeMB: Int
    public var redactSecrets: Bool

    public enum CodingKeys: String, CodingKey {
        case autoLoggingEnabled, logDirectoryPath, format, maxFileSizeMB, redactSecrets
    }
    
    public init(
        autoLoggingEnabled: Bool = false,
        logDirectoryPath: String? = nil,
        format: SessionLogFormat = .plainText,
        maxFileSizeMB: Int = 50,
        redactSecrets: Bool = true
    ) {
        self.autoLoggingEnabled = autoLoggingEnabled
        if let path = logDirectoryPath {
            self.logDirectoryPath = path
        } else {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            self.logDirectoryPath = docs.appendingPathComponent("AetherTerm/Logs", isDirectory: true).path
        }
        self.format = format
        self.maxFileSizeMB = maxFileSizeMB
        self.redactSecrets = redactSecrets
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.autoLoggingEnabled = try container.decodeIfPresent(Bool.self, forKey: .autoLoggingEnabled) ?? false
        if let path = try container.decodeIfPresent(String.self, forKey: .logDirectoryPath) {
            self.logDirectoryPath = path
        } else {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            self.logDirectoryPath = docs.appendingPathComponent("AetherTerm/Logs", isDirectory: true).path
        }
        self.format = try container.decodeIfPresent(SessionLogFormat.self, forKey: .format) ?? .plainText
        self.maxFileSizeMB = try container.decodeIfPresent(Int.self, forKey: .maxFileSizeMB) ?? 50
        self.redactSecrets = try container.decodeIfPresent(Bool.self, forKey: .redactSecrets) ?? true
    }
}

/// Stateful ANSI CSI/OSC/control-character stripper that maintains parser state across PTY chunks
/// so escape sequences split across reads are stripped cleanly without leaking fragments.
public struct ANSIStreamStripper: Sendable {
    private enum State {
        case ground
        case escape
        case csi(count: Int)
        case osc(count: Int)
        case oscEscape(count: Int)
        case charset
    }

    private var state: State = .ground
    private var pendingCR = false
    private static let maxCSILength = 4096
    private static let maxOSCLength = 16384

    public init() {}

    public mutating func process(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        var out = String.UnicodeScalarView()
        out.reserveCapacity(text.unicodeScalars.count)

        for scalar in text.unicodeScalars {
            let v = scalar.value
            if pendingCR {
                pendingCR = false
                if v == 0x0A {
                    out.append(UnicodeScalar(0x0A))
                    continue
                } else {
                    out.append(UnicodeScalar(0x0A))
                }
            }

            switch state {
            case .ground:
                if v == 0x1B {
                    state = .escape
                } else if v == 0x0D {
                    pendingCR = true
                } else if v == 0x0A || v == 0x09 {
                    out.append(scalar)
                } else if (v <= 0x1F) || v == 0x7F {
                    // Drop remaining non-printable C0/DEL control bytes
                    continue
                } else {
                    out.append(scalar)
                }

            case .escape:
                if v == 0x5B { // '[' CSI
                    state = .csi(count: 0)
                } else if v == 0x5D { // ']' OSC
                    state = .osc(count: 0)
                } else if v == 0x28 || v == 0x29 || v == 0x2A || v == 0x2B { // ()*+
                    state = .charset
                } else if Self.isSingleCharEscape(v) {
                    state = .ground
                } else {
                    state = .ground
                }

            case .charset:
                state = .ground

            case .csi(let count):
                if v >= 0x40 && v <= 0x7E {
                    state = .ground
                } else if count + 1 >= Self.maxCSILength {
                    state = .ground
                } else {
                    state = .csi(count: count + 1)
                }

            case .osc(let count):
                if v == 0x07 { // BEL terminates OSC
                    state = .ground
                } else if v == 0x1B {
                    state = .oscEscape(count: count + 1)
                } else if count + 1 >= Self.maxOSCLength {
                    state = .ground
                } else {
                    state = .osc(count: count + 1)
                }

            case .oscEscape(let count):
                if v == 0x5C { // '\' ST terminates OSC
                    state = .ground
                } else if v == 0x07 {
                    state = .ground
                } else if count + 1 >= Self.maxOSCLength {
                    state = .ground
                } else {
                    state = .osc(count: count + 1)
                }
            }
        }

        return String(out)
    }

    public mutating func finish() -> String {
        state = .ground
        if pendingCR {
            pendingCR = false
            return "\n"
        }
        return ""
    }

    private static func isSingleCharEscape(_ v: UInt32) -> Bool {
        switch v {
        case 0x37, 0x38, 0x44, 0x45, 0x48, 0x4D, 0x4E, 0x4F,
             0x50, 0x56, 0x57, 0x58, 0x59, 0x5A, 0x3D, 0x3C,
             0x3E, 0x63, 0x7E, 0x7D, 0x7C:
            return true
        default:
            return false
        }
    }
}

/// Stateful secret redactor scrubbing PEM blocks, Bearer/Authorization headers, and password prompts
/// before audit log data is flushed to `0o600` disk files.
public struct SessionLogRedactor: Sendable {
    private var insidePEMBlock = false

    public init() {}

    private static let pemBeginRegex = try? NSRegularExpression(
        pattern: "-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----",
        options: []
    )
    private static let pemEndRegex = try? NSRegularExpression(
        pattern: "-----END [A-Z0-9 ]*PRIVATE KEY-----",
        options: []
    )
    private static let bearerRegex = try? NSRegularExpression(
        pattern: "(?i)\\bBearer\\s+(?!\\[REDACTED\\])([^\\s\"'\\r\\n]+)",
        options: []
    )
    private static let authHeaderRegex = try? NSRegularExpression(
        pattern: "(?i)(Authorization\\s*:\\s*)(?!\\[REDACTED\\]|Bearer\\s+\\[REDACTED\\])((?:Basic|Token|Digest)\\s+[^\\r\\n\"']+|[^\\r\\n\"']+)",
        options: []
    )
    private static let passwordPromptRegex = try? NSRegularExpression(
        pattern: "(?im)^([^\\r\\n]*(?:password|passwd|passphrase|enter\\s+pin)[^\\r\\n:：]*[:：])([ \\t]*(?!\\[REDACTED\\])\\S[^\\r\\n]*)$",
        options: []
    )
    private static let inlineSecretAssignmentRegex = try? NSRegularExpression(
        pattern: "(?i)\\b(password|passwd|secret|token|api[-_]?key|access[-_]?key)\\s*=\\s*(?!\\[REDACTED\\])(\"[^\"]*\"|'[^']*'|[^\\s\\r\\n]+)",
        options: []
    )
    private static let inlineURLCredentialRegex = try? NSRegularExpression(
        pattern: "(https?|socks5h?)://([^:\\s/@]+):([^@\\s]+)@",
        options: []
    )
    private static let rawAnsiTokenRegex = try? NSRegularExpression(
        pattern: "\\x1B(?:\\[[0-?]*[ -/]*[@-~]|\\].*?(?:\\x07|\\x1B\\\\)|[()\\*+][0-9A-Za-z]|[78DEHMNOPVWXYZ=<>c~}|])",
        options: []
    )

    /// Single-shot convenience redactor for complete plain-text log strings.
    public static func redact(_ text: String) -> String {
        var redactor = SessionLogRedactor()
        return redactor.redactChunk(text) + redactor.flush()
    }

    /// Single-shot convenience redactor for raw ANSI strings using an ANSI-stripped shadow mapping.
    public static func redactRawAnsi(_ text: String) -> String {
        var redactor = SessionLogRedactor()
        return redactor.redactRawAnsiChunk(text) + redactor.flushRawAnsi()
    }

    private var pendingLine: String = ""
    private var pendingRawLine: String = ""
    private static let maxPendingLineChars = 8192
    private static let maxPendingRawLineChars = 16384

    public var hasPendingData: Bool {
        !pendingLine.isEmpty || !pendingRawLine.isEmpty
    }

    /// Incrementally redacts a plain-text PTY chunk while holding incomplete lines until `\n`
    /// (bounded by `maxPendingLineChars`) so arbitrary chunk splits cannot bypass secret redaction.
    public mutating func redactChunk(_ chunk: String) -> String {
        guard !chunk.isEmpty else { return chunk }

        let combined = pendingLine + chunk
        pendingLine = ""

        if let lastNewlineIdx = combined.lastIndex(of: "\n") {
            let splitIdx = combined.index(after: lastNewlineIdx)
            let completePart = String(combined[..<splitIdx])
            let trailingPart = String(combined[splitIdx...])
            let completeOutput = processText(completePart)
            if trailingPart.isEmpty {
                return completeOutput
            }
            if trailingPart.count > Self.maxPendingLineChars {
                return completeOutput + processText(trailingPart)
            }
            pendingLine = trailingPart
            return completeOutput
        } else {
            if combined.count > Self.maxPendingLineChars {
                return processText(combined)
            }
            pendingLine = combined
            return ""
        }
    }

    /// Flushes and redacts any trailing incomplete plain-text line buffered in `pendingLine`.
    public mutating func flush() -> String {
        guard !pendingLine.isEmpty else { return "" }
        let trailing = pendingLine
        pendingLine = ""
        return processText(trailing)
    }

    /// Incrementally redacts a `.rawAnsi` PTY chunk using an ANSI-stripped shadow mapping so
    /// embedded SGR/CSI sequences between keywords and secrets cannot defeat redaction.
    public mutating func redactRawAnsiChunk(_ chunk: String) -> String {
        guard !chunk.isEmpty else { return chunk }

        let combined = pendingRawLine + chunk
        pendingRawLine = ""

        if let lastNewlineIdx = combined.lastIndex(of: "\n") {
            let splitIdx = combined.index(after: lastNewlineIdx)
            let completePart = String(combined[..<splitIdx])
            let trailingPart = String(combined[splitIdx...])
            let completeOutput = processRawAnsiText(completePart)
            if trailingPart.isEmpty {
                return completeOutput
            }
            if trailingPart.count > Self.maxPendingRawLineChars {
                return completeOutput + processRawAnsiText(trailingPart)
            }
            pendingRawLine = trailingPart
            return completeOutput
        } else {
            if combined.count > Self.maxPendingRawLineChars {
                return processRawAnsiText(combined)
            }
            pendingRawLine = combined
            return ""
        }
    }

    /// Flushes and redacts any trailing incomplete `.rawAnsi` line buffered in `pendingRawLine`.
    public mutating func flushRawAnsi() -> String {
        guard !pendingRawLine.isEmpty else { return "" }
        let trailing = pendingRawLine
        pendingRawLine = ""
        return processRawAnsiText(trailing)
    }

    private mutating func processRawAnsiText(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        var output = ""
        var cursor = text.startIndex
        while cursor < text.endIndex {
            let lineEnd: String.Index
            if let nl = text[cursor...].firstIndex(of: "\n") {
                lineEnd = text.index(after: nl)
            } else {
                lineEnd = text.endIndex
            }
            let rawLine = String(text[cursor..<lineEnd])
            output += processRawAnsiLine(rawLine)
            cursor = lineEnd
        }
        return output
    }

    private mutating func processRawAnsiLine(_ rawLine: String) -> String {
        let (plain, utf16Map) = buildShadowMap(for: rawLine)
        let plainFullRange = NSRange(plain.startIndex..<plain.endIndex, in: plain)

        if insidePEMBlock {
            if let endRegex = Self.pemEndRegex,
               endRegex.firstMatch(in: plain, options: [], range: plainFullRange) != nil {
                insidePEMBlock = false
            }
            return ""
        }

        if let beginRegex = Self.pemBeginRegex,
           let beginMatch = beginRegex.firstMatch(in: plain, options: [], range: plainFullRange) {
            var prefixRaw = ""
            if beginMatch.range.location > 0, beginMatch.range.location < utf16Map.count {
                let cutIdx = utf16Map[beginMatch.range.location].start
                prefixRaw = redactRawAnsiLineSecrets(String(rawLine[..<cutIdx]))
            }
            insidePEMBlock = true
            if let endRegex = Self.pemEndRegex,
               endRegex.firstMatch(in: plain, options: [], range: plainFullRange) != nil {
                insidePEMBlock = false
            }
            return prefixRaw + "[REDACTED PRIVATE KEY BLOCK]\n"
        }

        return redactRawAnsiLineSecrets(rawLine, precomputedShadow: (plain, utf16Map))
    }

    private func buildShadowMap(for raw: String) -> (plain: String, utf16ToRaw: [(start: String.Index, end: String.Index)]) {
        var ansiRanges: [Range<String.Index>] = []
        if let regex = Self.rawAnsiTokenRegex {
            let fullRange = NSRange(raw.startIndex..<raw.endIndex, in: raw)
            for match in regex.matches(in: raw, options: [], range: fullRange) {
                if let r = Range(match.range, in: raw) {
                    ansiRanges.append(r)
                }
            }
        }

        var plain = ""
        plain.reserveCapacity(raw.count)
        var map: [(start: String.Index, end: String.Index)] = []
        map.reserveCapacity(raw.utf16.count)

        var ansiIdx = 0
        var idx = raw.startIndex
        while idx < raw.endIndex {
            if ansiIdx < ansiRanges.count && idx == ansiRanges[ansiIdx].lowerBound {
                idx = ansiRanges[ansiIdx].upperBound
                ansiIdx += 1
                continue
            }
            let nextIdx = raw.index(after: idx)
            let ch = raw[idx]
            let chStr = String(ch)
            plain.append(ch)
            let unitCount = chStr.utf16.count
            for _ in 0..<unitCount {
                map.append((start: idx, end: nextIdx))
            }
            idx = nextIdx
        }
        return (plain, map)
    }

    private func redactRawAnsiLineSecrets(
        _ rawLine: String,
        precomputedShadow: (plain: String, utf16ToRaw: [(start: String.Index, end: String.Index)])? = nil
    ) -> String {
        guard !rawLine.isEmpty else { return rawLine }
        let (plain, map) = precomputedShadow ?? buildShadowMap(for: rawLine)
        guard !plain.isEmpty, !map.isEmpty else { return rawLine }

        let plainNSRange = NSRange(plain.startIndex..<plain.endIndex, in: plain)
        var rawReplacements: [(range: Range<String.Index>, replacement: String)] = []

        func collect(_ regex: NSRegularExpression?, group: Int, replacement: String) {
            guard let regex else { return }
            for match in regex.matches(in: plain, options: [], range: plainNSRange) {
                guard group < match.numberOfRanges else { continue }
                let ns = match.range(at: group)
                guard ns.location != NSNotFound, ns.length > 0 else { continue }
                let startOff = ns.location
                let endOff = ns.location + ns.length - 1
                guard startOff >= 0, endOff < map.count else { continue }
                let rawRange = map[startOff].start..<map[endOff].end
                rawReplacements.append((rawRange, replacement))
            }
        }

        collect(Self.bearerRegex, group: 1, replacement: "[REDACTED]")
        collect(Self.authHeaderRegex, group: 2, replacement: "[REDACTED]")
        collect(Self.passwordPromptRegex, group: 2, replacement: " [REDACTED]")
        collect(Self.inlineSecretAssignmentRegex, group: 2, replacement: "[REDACTED]")
        collect(Self.inlineURLCredentialRegex, group: 3, replacement: "[REDACTED]")

        guard !rawReplacements.isEmpty else { return rawLine }

        // Sort ascending by lowerBound and coalesce overlapping spans
        rawReplacements.sort { $0.range.lowerBound < $1.range.lowerBound }
        var merged: [(range: Range<String.Index>, replacement: String)] = []
        for item in rawReplacements {
            if let last = merged.last, item.range.lowerBound <= last.range.upperBound {
                let newUpper = max(last.range.upperBound, item.range.upperBound)
                merged[merged.count - 1] = (last.range.lowerBound..<newUpper, last.replacement)
            } else {
                merged.append(item)
            }
        }

        var result = ""
        result.reserveCapacity(rawLine.count)
        var cursor = rawLine.startIndex
        for item in merged {
            if cursor < item.range.lowerBound {
                result += rawLine[cursor..<item.range.lowerBound]
            }
            result += item.replacement
            cursor = item.range.upperBound
        }
        if cursor < rawLine.endIndex {
            result += rawLine[cursor..<rawLine.endIndex]
        }
        return result
    }

    private mutating func processText(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        var output = ""
        var remaining = text

        while !remaining.isEmpty {
            if insidePEMBlock {
                if let endRegex = Self.pemEndRegex,
                   let endMatch = endRegex.firstMatch(in: remaining, options: [], range: NSRange(remaining.startIndex..<remaining.endIndex, in: remaining)),
                   let endRange = Range(endMatch.range, in: remaining) {
                    insidePEMBlock = false
                    var resumeIdx = endRange.upperBound
                    if resumeIdx < remaining.endIndex, remaining[resumeIdx] == "\r" {
                        resumeIdx = remaining.index(after: resumeIdx)
                    }
                    if resumeIdx < remaining.endIndex, remaining[resumeIdx] == "\n" {
                        resumeIdx = remaining.index(after: resumeIdx)
                    }
                    remaining = String(remaining[resumeIdx...])
                    continue
                } else {
                    // Entire remainder is still inside the private key PEM block
                    remaining = ""
                    break
                }
            }

            if let beginRegex = Self.pemBeginRegex,
               let beginMatch = beginRegex.firstMatch(in: remaining, options: [], range: NSRange(remaining.startIndex..<remaining.endIndex, in: remaining)),
               let beginRange = Range(beginMatch.range, in: remaining) {
                let prefix = String(remaining[..<beginRange.lowerBound])
                output += redactLineSecrets(prefix)
                output += "[REDACTED PRIVATE KEY BLOCK]\n"
                insidePEMBlock = true
                remaining = String(remaining[beginRange.upperBound...])
            } else {
                output += redactLineSecrets(remaining)
                remaining = ""
            }
        }

        return output
    }

    private func redactLineSecrets(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var result = text

        let replacements: [(NSRegularExpression?, String)] = [
            (Self.bearerRegex, "Bearer [REDACTED]"),
            (Self.authHeaderRegex, "$1[REDACTED]"),
            (Self.passwordPromptRegex, "$1 [REDACTED]"),
            (Self.inlineSecretAssignmentRegex, "$1=[REDACTED]"),
            (Self.inlineURLCredentialRegex, "$1://$2:[REDACTED]@")
        ]

        for (regex, template) in replacements {
            guard let regex else { continue }
            let nsRange = NSRange(result.startIndex..<result.endIndex, in: result)
            result = regex.stringByReplacingMatches(in: result, options: [], range: nsRange, withTemplate: template)
        }

        return result
    }
}

/// Asynchronous, high-throughput session audit logger with automated log rotation
public final class SessionLogger: @unchecked Sendable {
    public let sessionId: UUID
    public let sessionName: String
    public let host: String
    public let username: String
    public let config: SessionLogConfig
    
    private let queue = DispatchQueue(label: "com.apexterm.session-logger", qos: .utility)
    private var fileHandle: FileHandle?
    private var currentFileURL: URL?
    private var currentFileSize: UInt64 = 0
    private var isClosed = false
    private var _lastWriteError: String?
    private var utf8Decoder = UTF8StreamDecoder()
    private var ansiStripper = ANSIStreamStripper()
    private var redactor = SessionLogRedactor()
    private var pendingFlushWorkItem: DispatchWorkItem?
    private static let idleFlushDelay: DispatchTimeInterval = .milliseconds(120)
    private static let ansiRegex = try? NSRegularExpression(
        pattern: "\\x1B(?:\\[[0-?]*[ -/]*[@-~]|\\].*?(?:\\x07|\\x1B\\\\)|[()\\*+][0-9A-Za-z]|[78DEHMNOPVWXYZ=<>c~}|])",
        options: []
    )
    private static let controlCharRegex = try? NSRegularExpression(
        pattern: "[\\x00-\\x08\\x0B\\x0C\\x0E-\\x1F\\x7F]",
        options: []
    )
    private static let timestampFormatterLock = NSLock()
    private static let fileTimestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        return formatter
    }()

    private static func formatFileTimestamp(_ date: Date = Date()) -> String {
        timestampFormatterLock.lock()
        defer { timestampFormatterLock.unlock() }
        return fileTimestampFormatter.string(from: date)
    }
    
    public init(
        session: Session,
        config: SessionLogConfig = SessionLogConfig()
    ) {
        self.sessionId = session.id
        self.sessionName = session.name
        self.host = session.host
        self.username = session.username
        self.config = config
        
        setupLogFile()
    }

    deinit {
        try? fileHandle?.close()
    }
    
    public var activeFileURL: URL? {
        queue.sync { currentFileURL }
    }

    public var lastWriteError: String? {
        queue.sync { _lastWriteError }
    }

    private func buildHeaderStamp(isRotation: Bool = false) -> String {
        let marker = isRotation ? "Rotated" : "Started"
        return "=== AetherTerm Session Log \(marker) at \(Date()) ===\n" +
               "=== Target: \(username)@\(host) [\(sessionName)] ===\n\n"
    }

    private func openPrivateLogFile(at fileURL: URL) -> FileHandle? {
        let fd = open(fileURL.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        if fd >= 0 {
            return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }
        if errno == EEXIST {
            _ = chmod(fileURL.path, 0o600)
            return try? FileHandle(forWritingTo: fileURL)
        }
        _lastWriteError = String(cString: strerror(errno))
        return nil
    }

    private func writeLocked(_ data: Data, to handle: FileHandle) -> Bool {
        do {
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
            currentFileSize += UInt64(data.count)
            return true
        } catch {
            _lastWriteError = error.localizedDescription
            return false
        }
    }
    
    private func setupLogFile() {
        queue.async { [weak self] in
            guard let self = self else { return }
            let expandedDirPath = (self.config.logDirectoryPath as NSString).expandingTildeInPath
            let dir = URL(fileURLWithPath: expandedDirPath, isDirectory: true)
            do {
                try FileManager.default.createDirectory(
                    at: dir,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                _ = chmod(dir.path, 0o700)
            } catch {
                self._lastWriteError = error.localizedDescription
                return
            }
            
            let dateStr = Self.formatFileTimestamp()
            func sanitizeFilenameComponent(_ raw: String, fallback: String) -> String {
                let cleaned = raw
                    .replacingOccurrences(of: "/", with: "-")
                    .replacingOccurrences(of: ":", with: "-")
                    .replacingOccurrences(of: "\0", with: "")
                    .replacingOccurrences(of: " ", with: "_")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return cleaned.isEmpty ? fallback : cleaned
            }
            let safeName = sanitizeFilenameComponent(self.sessionName, fallback: "session")
            let safeUser = sanitizeFilenameComponent(self.username, fallback: "user")
            let safeHost = sanitizeFilenameComponent(self.host, fallback: "host")
            let uniqueSuffix = UUID().uuidString.prefix(8)
            let fileName = "\(dateStr)_\(safeName)_\(safeUser)@\(safeHost)_\(uniqueSuffix).log"
            let fileURL = dir.appendingPathComponent(fileName)
            
            self.currentFileURL = fileURL
            self.fileHandle = self.openPrivateLogFile(at: fileURL)
            let existingSize = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.uint64Value ?? 0
            self.currentFileSize = existingSize
            
            if let handle = self.fileHandle, let data = self.buildHeaderStamp(isRotation: false).data(using: .utf8) {
                _ = self.writeLocked(data, to: handle)
            }
        }
    }
    
    /// Asynchronously writes chunk of raw PTY bytes to the log file
    public func appendData(_ rawData: Data) {
        guard !rawData.isEmpty else { return }
        queue.async { [weak self] in
            guard let self = self, !self.isClosed, let handle = self.fileHandle else { return }
            self.pendingFlushWorkItem?.cancel()
            self.pendingFlushWorkItem = nil

            let dataToWrite: Data
            if self.config.format == .plainText {
                let decoded = self.utf8Decoder.decode(rawData)
                let cleaned = self.ansiStripper.process(decoded)
                let finalString = self.config.redactSecrets ? self.redactor.redactChunk(cleaned) : cleaned
                dataToWrite = Data(finalString.utf8)
            } else if self.config.redactSecrets {
                let decoded = self.utf8Decoder.decode(rawData)
                let finalString = self.redactor.redactRawAnsiChunk(decoded)
                dataToWrite = Data(finalString.utf8)
            } else {
                dataToWrite = rawData
            }
            
            if !dataToWrite.isEmpty {
                _ = self.writeLocked(dataToWrite, to: handle)
                self.rotateIfNeededLocked()
            }

            if self.config.redactSecrets && self.redactor.hasPendingData {
                self.scheduleIdleFlushLocked()
            }
        }
    }

    private func scheduleIdleFlushLocked() {
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.isClosed, let handle = self.fileHandle else { return }
            self.pendingFlushWorkItem = nil
            let flushed: String
            if self.config.format == .plainText {
                flushed = self.redactor.flush()
            } else {
                flushed = self.redactor.flushRawAnsi()
            }
            if !flushed.isEmpty {
                _ = self.writeLocked(Data(flushed.utf8), to: handle)
                self.rotateIfNeededLocked()
            }
        }
        pendingFlushWorkItem = item
        queue.asyncAfter(deadline: .now() + Self.idleFlushDelay, execute: item)
    }

    private func rotateIfNeededLocked() {
        let limitBytes = UInt64(max(1, self.config.maxFileSizeMB)) * 1024 * 1024
        if self.currentFileSize >= limitBytes {
            self.rotateLogFile()
        }
    }
    
    /// Maximum number of rotated `.1`..`.N` archive files kept per session log before pruning oldest.
    public static let maxRotatedFileCount = 10
    private var rotationSequence: Int = 0

    private func rotateLogFile() {
        guard let oldURL = currentFileURL else { return }
        try? fileHandle?.close()
        fileHandle = nil

        let fm = FileManager.default
        // Use a strictly monotonic sequence so pruned low indices are never recycled alongside newer archives.
        var index = rotationSequence + 1
        var rotatedURL = oldURL.appendingPathExtension("\(index)")
        while fm.fileExists(atPath: rotatedURL.path) {
            index += 1
            rotatedURL = oldURL.appendingPathExtension("\(index)")
        }
        rotationSequence = index
        
        do {
            try fm.moveItem(at: oldURL, to: rotatedURL)
        } catch {
            _lastWriteError = error.localizedDescription
        }

        // Enforce bounded disk retention by pruning oldest rotated files beyond `maxRotatedFileCount`.
        if rotationSequence > Self.maxRotatedFileCount {
            let pruneUpTo = rotationSequence - Self.maxRotatedFileCount
            for staleIdx in 1...pruneUpTo {
                let staleURL = oldURL.appendingPathExtension("\(staleIdx)")
                if fm.fileExists(atPath: staleURL.path) {
                    try? fm.removeItem(at: staleURL)
                }
            }
        }
        
        currentFileSize = 0
        fileHandle = openPrivateLogFile(at: oldURL)
        if let handle = fileHandle, let data = buildHeaderStamp(isRotation: true).data(using: .utf8) {
            _ = writeLocked(data, to: handle)
        }
    }
    
    public func close() {
        queue.sync {
            guard !isClosed else { return }
            isClosed = true
            pendingFlushWorkItem?.cancel()
            pendingFlushWorkItem = nil
            if let handle = fileHandle {
                if config.format == .plainText {
                    let trailingRaw = ansiStripper.process(utf8Decoder.finish()) + ansiStripper.finish()
                    let trailing = config.redactSecrets ? (redactor.redactChunk(trailingRaw) + redactor.flush()) : trailingRaw
                    if !trailing.isEmpty, let trailingData = trailing.data(using: .utf8) {
                        _ = writeLocked(trailingData, to: handle)
                    }
                } else if config.redactSecrets {
                    let trailingRaw = utf8Decoder.finish()
                    let trailing = redactor.redactRawAnsiChunk(trailingRaw) + redactor.flushRawAnsi()
                    if !trailing.isEmpty, let trailingData = trailing.data(using: .utf8) {
                        _ = writeLocked(trailingData, to: handle)
                    }
                }
                let footer = "\n=== AetherTerm Session Log Ended at \(Date()) ===\n"
                if let data = footer.data(using: .utf8) {
                    _ = writeLocked(data, to: handle)
                }
                try? handle.close()
            }
            fileHandle = nil
        }
    }
    
    /// Strips ANSI CSI sequences, OSC hyperlinks, and non-printable control bytes
    public static func stripANSI(from text: String) -> String {
        var stripper = ANSIStreamStripper()
        return stripper.process(text) + stripper.finish()
    }
}

/// Helper to detect and extract the output block of the most recently executed terminal command
public enum CommandBoundaryDetector {
    
    /// Extracts output between the last command execution line and the trailing prompt
    public static func extractLastCommandOutput(from lines: [String]) -> String? {
        guard !lines.isEmpty else { return nil }
        
        // Filter out trailing blank lines
        var activeLines = lines
        while let last = activeLines.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
            activeLines.removeLast()
        }
        guard activeLines.count >= 2 else { return nil }
        
        // Find last prompt index from bottom up
        // Standard prompt markers: $, #, >, %, ❯, ➜
        let inlineUnanchoredPrompts = ["❯", "➜"]
        let anchoredPrompts = ["$", "#", "%", ">"]
        
        var promptIndices: [Int] = []
        for (i, line) in activeLines.enumerated().reversed() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let isPrompt = inlineUnanchoredPrompts.contains { marker in
                trimmed.hasSuffix(marker) || trimmed.contains("\(marker) ")
            } || anchoredPrompts.contains { marker in
                if trimmed.hasSuffix(marker) { return true }
                var searchStart = trimmed.startIndex
                while let range = trimmed.range(of: "\(marker) ", range: searchStart..<trimmed.endIndex) {
                    if range.lowerBound > trimmed.startIndex {
                        let prev = trimmed[trimmed.index(before: range.lowerBound)]
                        if !prev.isWhitespace { return true }
                    }
                    searchStart = range.upperBound
                }
                return false
            }
            if isPrompt {
                promptIndices.append(i)
                if promptIndices.count >= 2 {
                    break
                }
            }
        }
        
        // If we found at least 2 prompts, the output is between promptIndices[1] + 1 and promptIndices[0] - 1
        if promptIndices.count >= 2 {
            let start = promptIndices[1] + 1
            let end = promptIndices[0]
            if start <= end {
                let slice = activeLines[start..<end]
                let joined = slice.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if !joined.isEmpty { return joined }
            }
        }
        
        // Fallback: take up to 30 lines preceding the last line
        let end = activeLines.count - 1
        let start = max(0, end - 30)
        let slice = activeLines[start..<end]
        let joined = slice.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return joined.isEmpty ? nil : joined
    }
}
