import Foundation
import os
import ApexCore

/// Lightweight non-recursive unfair lock avoiding Objective-C `NSLock` dispatch overhead on hot paths.
private final class FastUnfairLock: @unchecked Sendable {
    private let ptr: UnsafeMutablePointer<os_unfair_lock_s>

    init() {
        ptr = .allocate(capacity: 1)
        ptr.initialize(to: os_unfair_lock_s())
    }

    deinit {
        ptr.deinitialize(count: 1)
        ptr.deallocate()
    }

    @inline(__always)
    func lock() {
        os_unfair_lock_lock(ptr)
    }

    @inline(__always)
    func unlock() {
        os_unfair_lock_unlock(ptr)
    }

    @inline(__always)
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        os_unfair_lock_lock(ptr)
        defer { os_unfair_lock_unlock(ptr) }
        return try body()
    }
}

/// Individual styled terminal cell
public struct TerminalCell: Equatable, Sendable {
    public var char: Character
    public var fgHex: String?
    public var isBold: Bool
    public var ansiColorIndex: Int?
    var isContinuation = false
    var extraStyle = SGRStyle(foreground: nil, index: nil, bold: false)
    var style: SGRStyle {
        var result = extraStyle
        result.foreground = fgHex; result.index = ansiColorIndex; result.bold = isBold
        return result
    }
    
    public init(char: Character, fgHex: String? = nil, isBold: Bool = false, ansiColorIndex: Int? = nil) {
        self.char = char
        self.fgHex = fgHex
        self.isBold = isBold
        self.ansiColorIndex = ansiColorIndex
    }
}

/// Parsed remote clipboard write request delivered via OSC 52.
public struct OSC52WriteRequest: Sendable, Equatable {
    public let selection: String
    public let text: String
    public let byteCount: Int

    public init(selection: String, text: String, byteCount: Int) {
        self.selection = selection
        self.text = text
        self.byteCount = byteCount
    }
}

/// Safe parser for OSC 52 (`<selection>;<base64>`) payloads.
/// Rejects clipboard read queries (`?`) and enforces a strict decoded size limit.
public enum OSC52Parser {
    public static let defaultMaxDecodedBytes = 100 * 1024

    public static func parse(payload: String, maxDecodedBytes: Int = defaultMaxDecodedBytes) -> OSC52WriteRequest? {
        guard let semicolonIndex = payload.firstIndex(of: ";") else { return nil }
        let selection = String(payload[..<semicolonIndex])
        let dataSlice = payload[payload.index(after: semicolonIndex)...]
        let trimmed = dataSlice.trimmingCharacters(in: .whitespacesAndNewlines)
        // Security guardrail: never allow remote processes to query or read local clipboard.
        if trimmed == "?" || trimmed.isEmpty { return nil }
        let compactBase64 = String(trimmed.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) })
        guard !compactBase64.isEmpty else { return nil }
        if (compactBase64.count * 3) / 4 > maxDecodedBytes + 3 { return nil }
        guard let decoded = Data(base64Encoded: compactBase64),
              !decoded.isEmpty,
              decoded.count <= maxDecodedBytes else {
            return nil
        }
        guard let text = String(data: decoded, encoding: .utf8) else { return nil }
        return OSC52WriteRequest(selection: selection, text: text, byteCount: decoded.count)
    }
}

/// Parsed desktop notification delivered via OSC 9 or OSC 777.
public struct OSCDesktopNotification: Sendable, Equatable {
    public let title: String?
    public let body: String

    public init(title: String?, body: String) {
        self.title = title
        self.body = body
    }
}

/// Safe parser for OSC 9 (`9;<body>`) and OSC 777 (`777;notify;<title>;<body>`) sequences.
/// Explicitly ignores ConEmu / Windows Terminal progress subcommands (`9;4;...`),
/// strips control characters, and bounds payloads to `maxPayloadBytes`.
public enum OSCNotificationParser {
    public static let maxPayloadBytes = 1024

    public static func parse(payload: String) -> OSCDesktopNotification? {
        if payload.hasPrefix("9;") {
            let rest = String(payload.dropFirst(2))
            // Ignore ConEmu / Windows Terminal OSC 9;4 progress reporting subcommands.
            if rest == "4" || rest.hasPrefix("4;") {
                return nil
            }
            let sanitizedBody = DesktopNotificationManager.sanitize(rest, maxUTF8Bytes: maxPayloadBytes)
            guard !sanitizedBody.isEmpty else { return nil }
            return OSCDesktopNotification(title: nil, body: sanitizedBody)
        }

        if payload.hasPrefix("777;") {
            let rest = String(payload.dropFirst(4))
            guard rest.hasPrefix("notify;") else { return nil }
            let notifyContent = String(rest.dropFirst("notify;".count))
            if let sep = notifyContent.firstIndex(of: ";") {
                let rawTitle = String(notifyContent[..<sep])
                let rawBody = String(notifyContent[notifyContent.index(after: sep)...])
                let title = DesktopNotificationManager.sanitize(rawTitle, maxUTF8Bytes: 256)
                let body = DesktopNotificationManager.sanitize(rawBody, maxUTF8Bytes: maxPayloadBytes)
                if body.isEmpty {
                    guard !title.isEmpty else { return nil }
                    return OSCDesktopNotification(title: nil, body: title)
                }
                return OSCDesktopNotification(title: title.isEmpty ? nil : title, body: body)
            } else {
                let body = DesktopNotificationManager.sanitize(notifyContent, maxUTF8Bytes: maxPayloadBytes)
                guard !body.isEmpty else { return nil }
                return OSCDesktopNotification(title: nil, body: body)
            }
        }

        return nil
    }
}

/// Zero-heap-allocation inline horizontal tab-stop bitset (`UInt64` x 8 = 512 columns)
/// with overflow `[UInt64]` fallback for ultra-wide terminals (> 512 columns).
internal struct TabStopBitset: Sendable, Equatable {
    private static let defaultWord0: UInt64 = 0x0101_0101_0101_0100 // cols 8, 16, 24, 32, 40, 48, 56
    private static let defaultWordN: UInt64 = 0x0101_0101_0101_0101 // cols 64*k + 0, 8, 16, 24, 32, 40, 48, 56

    private var w0: UInt64 = 0
    private var w1: UInt64 = 0
    private var w2: UInt64 = 0
    private var w3: UInt64 = 0
    private var w4: UInt64 = 0
    private var w5: UInt64 = 0
    private var w6: UInt64 = 0
    private var w7: UInt64 = 0
    private var overflowWords: [UInt64] = []
    private(set) var configuredColumns: Int = 0

    init(columns: Int = 120) {
        resetToEvery8(columns: columns)
    }

    mutating func resetToEvery8(columns: Int) {
        let cols = max(1, columns)
        configuredColumns = cols
        w0 = Self.defaultWord0
        w1 = Self.defaultWordN
        w2 = Self.defaultWordN
        w3 = Self.defaultWordN
        w4 = Self.defaultWordN
        w5 = Self.defaultWordN
        w6 = Self.defaultWordN
        w7 = Self.defaultWordN
        if cols <= 512 {
            if !overflowWords.isEmpty {
                overflowWords.removeAll(keepingCapacity: false)
            }
        } else {
            let totalWords = (cols + 63) >> 6
            let extraCount = totalWords - 8
            overflowWords = [UInt64](repeating: Self.defaultWordN, count: extraCount)
        }
        clearBitsFrom(column: cols)
    }

    mutating func resize(toColumns newColumns: Int) {
        let newCols = max(1, newColumns)
        if newCols == configuredColumns { return }
        if newCols < configuredColumns {
            configuredColumns = newCols
            clearBitsFrom(column: newCols)
            if newCols <= 512 && !overflowWords.isEmpty {
                overflowWords.removeAll(keepingCapacity: false)
            }
            return
        }
        let oldCols = configuredColumns
        configuredColumns = newCols
        if newCols > 512 {
            let neededExtra = ((newCols + 63) >> 6) - 8
            if overflowWords.count < neededExtra {
                overflowWords.append(contentsOf: repeatElement(UInt64(0), count: neededExtra - overflowWords.count))
            }
        }
        var col = (oldCols <= 0) ? 8 : (((oldCols + 7) / 8) * 8)
        if col == 0 { col = 8 }
        while col < newCols {
            set(at: col)
            col += 8
        }
    }

    @inline(__always)
    private func word(at index: Int) -> UInt64 {
        switch index {
        case 0: return w0
        case 1: return w1
        case 2: return w2
        case 3: return w3
        case 4: return w4
        case 5: return w5
        case 6: return w6
        case 7: return w7
        default:
            let extra = index - 8
            return (extra >= 0 && extra < overflowWords.count) ? overflowWords[extra] : 0
        }
    }

    @inline(__always)
    private mutating func setWord(_ value: UInt64, at index: Int) {
        switch index {
        case 0: w0 = value
        case 1: w1 = value
        case 2: w2 = value
        case 3: w3 = value
        case 4: w4 = value
        case 5: w5 = value
        case 6: w6 = value
        case 7: w7 = value
        default:
            let extra = index - 8
            guard extra >= 0 else { return }
            if extra >= overflowWords.count {
                overflowWords.append(contentsOf: repeatElement(UInt64(0), count: extra - overflowWords.count + 1))
            }
            overflowWords[extra] = value
        }
    }

    private mutating func clearBitsFrom(column startCol: Int) {
        let totalWords = 8 + overflowWords.count
        let firstWord = max(0, startCol >> 6)
        let bitOffset = startCol & 63
        if firstWord < totalWords {
            if bitOffset == 0 {
                setWord(0, at: firstWord)
            } else {
                let keepMask = (UInt64(1) << bitOffset) - 1
                setWord(word(at: firstWord) & keepMask, at: firstWord)
            }
            if firstWord + 1 < totalWords {
                for idx in (firstWord + 1)..<totalWords {
                    setWord(0, at: idx)
                }
            }
        }
    }

    mutating func set(at column: Int) {
        guard column >= 0 else { return }
        let wIdx = column >> 6
        let mask = UInt64(1) << (column & 63)
        setWord(word(at: wIdx) | mask, at: wIdx)
    }

    mutating func clear(at column: Int) {
        guard column >= 0 else { return }
        let wIdx = column >> 6
        if wIdx >= 8 + overflowWords.count { return }
        let mask = ~(UInt64(1) << (column & 63))
        setWord(word(at: wIdx) & mask, at: wIdx)
    }

    mutating func clearAll() {
        w0 = 0; w1 = 0; w2 = 0; w3 = 0; w4 = 0; w5 = 0; w6 = 0; w7 = 0
        for idx in overflowWords.indices {
            overflowWords[idx] = 0
        }
    }

    func nextStop(after column: Int, limit: Int) -> Int? {
        let start = max(0, column + 1)
        guard start < limit else { return nil }
        let maxWord = min(7 + overflowWords.count, (limit - 1) >> 6)
        var wIdx = start >> 6
        guard wIdx <= maxWord else { return nil }
        let firstMask = ~UInt64(0) << (start & 63)
        let firstMasked = word(at: wIdx) & firstMask
        if firstMasked != 0 {
            let hit = (wIdx << 6) + firstMasked.trailingZeroBitCount
            return hit < limit ? hit : nil
        }
        wIdx += 1
        while wIdx <= maxWord {
            let w = word(at: wIdx)
            if w != 0 {
                let hit = (wIdx << 6) + w.trailingZeroBitCount
                return hit < limit ? hit : nil
            }
            wIdx += 1
        }
        return nil
    }

    func previousStop(before column: Int, limit: Int) -> Int? {
        let maxCol = min(column, limit) - 1
        guard maxCol >= 0 else { return nil }
        var wIdx = min(7 + overflowWords.count, maxCol >> 6)
        if wIdx == (maxCol >> 6) {
            let bOff = maxCol & 63
            let mask = (bOff == 63) ? ~UInt64(0) : ((UInt64(1) << (bOff + 1)) - 1)
            let masked = word(at: wIdx) & mask
            if masked != 0 {
                return (wIdx << 6) + (63 - masked.leadingZeroBitCount)
            }
            wIdx -= 1
        }
        while wIdx >= 0 {
            let w = word(at: wIdx)
            if w != 0 {
                return (wIdx << 6) + (63 - w.leadingZeroBitCount)
            }
            wIdx -= 1
        }
        return nil
    }
}

/// High-performance circular line buffer for terminal scrollback history with real-time update notifications
public final class TerminalRingBuffer: @unchecked Sendable {
    private var historyLimit: Int
    public var maxLines: Int { lock.withLock { historyLimit } }
    private var buffer: [String]
    private var softWrappedFlags: [Bool]
    private var head: Int = 0
    private var count: Int = 0
    private let lock = FastUnfairLock()
    private let streamLock = FastUnfairLock()
    private var streamDecoder = UTF8StreamDecoder()
    
    private var activeLine: String = ""
    private var activeLineCols: Int = 0
    private var activeLineSoftWrapped: Bool = false
    private var isEditingActiveLine: Bool = false
    private var activeCells: [TerminalCell] = []
    private var belowActiveRows: [[TerminalCell]] = []
    private var belowActiveSoftWrapped: [Bool] = []
    private var cursorCol: Int = 0
    private var currentStyle = SGRStyle(foreground: nil, index: nil, bold: false)
    private var savedNormalStyle: SGRStyle?
    private var savedNormalAutoWrap: Bool? = nil
    private var currentFgHex: String? { get { currentStyle.foreground } set { currentStyle.foreground = newValue } }
    private var currentANSIIndex: Int? { get { currentStyle.index } set { currentStyle.index = newValue } }
    private var currentBold: Bool { get { currentStyle.bold } set { currentStyle.bold = newValue } }

    private func styledCell(_ char: Character) -> TerminalCell {
        var cell = TerminalCell(char: char, fgHex: currentFgHex, isBold: currentBold, ansiColorIndex: currentANSIIndex)
        cell.extraStyle = currentStyle
        return cell
    }

    private var hasBackgroundEraseColor: Bool {
        currentStyle.background != nil || currentStyle.backgroundIndex != nil
    }

    private func styledEraseCell() -> TerminalCell {
        var cell = TerminalCell(char: " ")
        cell.extraStyle.background = currentStyle.background
        cell.extraStyle.backgroundIndex = currentStyle.backgroundIndex
        return cell
    }
    private var pendingSequence: String = ""
    private let vtParser = VTParser()
    public let shellIntegration = ShellIntegrationTracker()
    private let triggerEvaluator = KeywordHighlighter()
    private var hasActionTriggers: Bool = false
    private var pendingTriggerRawLines: [String] = []
    private var lastEvaluatedActiveTriggerLine: String = ""
    private var screen: [[TerminalCell]]? = nil
    private var screenRows = 35
    private var screenColumns = 120
    private var normalBufferColumns = 120
    private var screenRow = 0
    private var screenColumn = 0
    private var scrollTop = 0
    private var scrollBottom = 34
    private var savedScreenPosition: (Int, Int)?
    private var _screenRevision: Int64 = 0
    private var _isCursorHidden: Bool = false
    private var _isApplicationCursorKeys: Bool = false
    private var _mouseTrackingMode = 0
    private var _isSGRMouseEnabled = false
    private var _isFocusReportingEnabled: Bool = false
    private var _isAutoWrapEnabled: Bool = true
    private var _isOriginModeEnabled: Bool = false
    private var tabStops = TabStopBitset(columns: 120)
    private var hasCustomTabStops: Bool = false
    private var _windowTitle: String? = nil
    private var _onWindowTitleChanged: (@Sendable (String?) -> Void)? = nil
    private var primaryKittyKeyboard = KittyKeyboardState()
    private var alternateKittyKeyboard = KittyKeyboardState()
    private var _modifyOtherKeysMode: ModifyOtherKeysMode = .disabled

    private static let focusInPayload = Data("\u{1B}[I".utf8)
    private static let focusOutPayload = Data("\u{1B}[O".utf8)
    public static let maxWindowTitleLength: Int = 256

    public var mouseTrackingMode: Int { lock.lock(); defer { lock.unlock() }; return _mouseTrackingMode }
    public var isSGRMouseEnabled: Bool { lock.lock(); defer { lock.unlock() }; return _isSGRMouseEnabled }

    /// Whether DEC `?1004` Focus In / Focus Out reporting is currently active.
    public var isFocusReportingEnabled: Bool {
        lock.lock(); defer { lock.unlock() }
        return _isFocusReportingEnabled
    }

    /// Encodes a terminal focus transition (`ESC [ I` / `ESC [ O`) when DEC `?1004` is enabled; returns `nil` otherwise.
    public func encodeFocusEvent(focused: Bool) -> Data? {
        lock.lock()
        let enabled = _isFocusReportingEnabled
        lock.unlock()
        guard enabled else { return nil }
        return focused ? Self.focusInPayload : Self.focusOutPayload
    }

    /// Whether DEC `?7` (`DECAWM` Auto-Wrap Mode) is active (default `true`).
    public var isAutoWrapEnabled: Bool {
        lock.lock(); defer { lock.unlock() }
        return _isAutoWrapEnabled
    }

    /// Whether DEC `?6` (`DECOM` Origin Mode) is active (default `false`).
    public var isOriginModeEnabled: Bool {
        lock.lock(); defer { lock.unlock() }
        return _isOriginModeEnabled
    }

    /// Latest sanitized remote terminal window title set via `OSC 0` or `OSC 2`.
    public var windowTitle: String? {
        lock.lock(); defer { lock.unlock() }
        return _windowTitle
    }

    /// Callback invoked strictly outside internal locks whenever `windowTitle` changes via `OSC 0`, `OSC 2`, or `RIS`.
    public var onWindowTitleChanged: (@Sendable (String?) -> Void)? {
        get { lock.withLock { _onWindowTitleChanged } }
        set { lock.withLock { _onWindowTitleChanged = newValue } }
    }

    private static func sanitizeWindowTitle(_ raw: String) -> String? {
        guard !raw.isEmpty else { return nil }
        var cleaned = String()
        cleaned.reserveCapacity(min(raw.count, maxWindowTitleLength))
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            if v < 0x20 || v == 0x7F || (v >= 0x80 && v <= 0x9F) {
                continue
            }
            if (v >= 0x202A && v <= 0x202E) || (v >= 0x2066 && v <= 0x2069) {
                continue
            }
            cleaned.unicodeScalars.append(scalar)
        }
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.count > maxWindowTitleLength {
            return String(trimmed.prefix(maxWindowTitleLength))
        }
        return trimmed
    }

    /// Active screen's Kitty Keyboard Protocol flags (primary vs alternate screen isolated).
    public var kittyKeyboardFlags: KittyKeyboardFlags {
        lock.lock(); defer { lock.unlock() }
        return screen != nil ? alternateKittyKeyboard.flags : primaryKittyKeyboard.flags
    }

    /// Active screen's Kitty Keyboard Protocol stack depth.
    public var kittyKeyboardStackDepth: Int {
        lock.lock(); defer { lock.unlock() }
        return screen != nil ? alternateKittyKeyboard.stackDepth : primaryKittyKeyboard.stackDepth
    }

    /// Current xterm `modifyOtherKeys` (`CSI > 4 ; N m`) mode.
    public var modifyOtherKeysMode: ModifyOtherKeysMode {
        lock.lock(); defer { lock.unlock() }
        return _modifyOtherKeysMode
    }

    /// Encodes a key input using the buffer's active Kitty keyboard flags, `modifyOtherKeys`, and cursor mode.
    public func encodeKittyKey(_ input: KittyKeyInput, optionAsMeta: Bool = true) -> String? {
        lock.lock()
        let flags = screen != nil ? alternateKittyKeyboard.flags : primaryKittyKeyboard.flags
        let mok = _modifyOtherKeysMode
        let appCursor = _isApplicationCursorKeys
        lock.unlock()
        return KittyKeyboardEncoder.encode(
            input,
            flags: flags,
            modifyOtherKeys: mok,
            applicationCursorKeys: appCursor,
            optionAsMeta: optionAsMeta
        )
    }

    public var screenRevision: Int64 {
        lock.lock(); defer { lock.unlock() }
        return _screenRevision
    }

    public var isApplicationCursorKeys: Bool {
        lock.lock(); defer { lock.unlock() }
        return _isApplicationCursorKeys
    }

    public var screenLines: [String]? {
        lock.lock(); defer { lock.unlock() }
        return screen?.map { renderCellsToString($0) }
    }

    /// Whether terminal is currently in alternate screen buffer mode (e.g. Vim, less, htop)
    public var isInAlternateScreen: Bool {
        lock.lock(); defer { lock.unlock() }
        return screen != nil
    }

    /// Current terminal dimensions (columns, rows)
    public var dimensions: (columns: Int, rows: Int) {
        lock.lock(); defer { lock.unlock() }
        return (screenColumns, screenRows)
    }

    public func setDimensions(columns: Int, rows: Int) {
        lock.lock()
        let oldCols = screenColumns
        let newCols = max(1, columns)
        let newRows = max(1, rows)
        if screenColumns == newCols && screenRows == newRows {
            lock.unlock()
            return
        }
        screenColumns = newCols
        screenRows = newRows
        tabStops.resize(toColumns: newCols)
        scrollTop = 0
        scrollBottom = max(0, newRows - 1)
        var needsUpdate = false
        if var grid = screen {
            grid = grid.prefix(screenRows).map {
                var row = Array($0.prefix(screenColumns))
                normalizeWideCells(&row)
                return row
            }
            while grid.count < screenRows { grid.append([]) }
            screen = grid
            screenRow = min(screenRow, screenRows - 1)
            screenColumn = min(screenColumn, screenColumns - 1)
            _screenRevision += 1
            needsUpdate = true
        } else if oldCols != newCols {
            normalBufferColumns = newCols
            if reflowNormalBufferLocked(from: oldCols, to: newCols) {
                needsUpdate = true
            }
        }
        let updateHandler = _onUpdate
        lock.unlock()
        if needsUpdate { updateHandler?() }
    }
    
    private var _onUpdate: (@Sendable () -> Void)?
    private var _onUpdateOwner: UUID?
    private var _onOSC52WriteRequest: (@Sendable (OSC52WriteRequest) -> Void)?
    private var _onDesktopNotification: (@Sendable (_ title: String?, _ body: String) -> Void)?
    private var _onTriggerSendResponse: (@Sendable (String) -> Void)?
    private var _onTriggerSendResponseOwner: UUID?
    private var _onTerminalQueryResponse: (@Sendable (String) -> Void)?
    private var _onTerminalQueryResponseOwner: UUID?
    private var _isTriggerAutoResponseEnabled: (@Sendable () -> Bool)?
    private var _isTriggerAutoResponseEnabledOwner: UUID?

    public var onUpdate: (@Sendable () -> Void)? {
        get { lock.withLock { _onUpdate } }
        set {
            lock.lock()
            _onUpdate = newValue
            _onUpdateOwner = nil
            lock.unlock()
        }
    }

    /// Registers an update callback owned by `owner`, so switching buffers or tearing down an older view
    /// never clobbers a newly mounted view's subscription.
    public func setUpdateHandler(owner: UUID, _ handler: (@Sendable () -> Void)?) {
        lock.lock()
        _onUpdate = handler
        _onUpdateOwner = (handler != nil) ? owner : nil
        lock.unlock()
    }

    /// Clears the update callback if it is owned by `owner` (or, when `clearLegacyUnowned` is true,
    /// if it was set via the legacy unowned `onUpdate` property).
    public func clearUpdateHandler(owner: UUID, clearLegacyUnowned: Bool = false) {
        lock.lock()
        if _onUpdateOwner == owner || (clearLegacyUnowned && _onUpdateOwner == nil) {
            _onUpdate = nil
            _onUpdateOwner = nil
        }
        lock.unlock()
    }

    /// Attaches view-managed response hooks without overwriting externally installed custom hooks,
    /// while allowing a newly mounted view to cleanly take over from an older view.
    internal func attachViewResponseHooks(
        owner: UUID,
        isTriggerAutoResponseEnabled: @escaping @Sendable () -> Bool,
        onTriggerSendResponse: @escaping @Sendable (String) -> Void,
        onTerminalQueryResponse: @escaping @Sendable (String) -> Void
    ) {
        lock.lock()
        if _isTriggerAutoResponseEnabled == nil || _isTriggerAutoResponseEnabledOwner != nil {
            _isTriggerAutoResponseEnabled = isTriggerAutoResponseEnabled
            _isTriggerAutoResponseEnabledOwner = owner
        }
        if _onTriggerSendResponse == nil || _onTriggerSendResponseOwner != nil {
            _onTriggerSendResponse = onTriggerSendResponse
            _onTriggerSendResponseOwner = owner
        }
        if _onTerminalQueryResponse == nil || _onTerminalQueryResponseOwner != nil {
            _onTerminalQueryResponse = onTerminalQueryResponse
            _onTerminalQueryResponseOwner = owner
        }
        lock.unlock()
    }

    /// Detaches only the view-managed response hooks owned by `owner`.
    internal func detachViewResponseHooks(owner: UUID) {
        lock.lock()
        if _isTriggerAutoResponseEnabledOwner == owner {
            _isTriggerAutoResponseEnabled = nil
            _isTriggerAutoResponseEnabledOwner = nil
        }
        if _onTriggerSendResponseOwner == owner {
            _onTriggerSendResponse = nil
            _onTriggerSendResponseOwner = nil
        }
        if _onTerminalQueryResponseOwner == owner {
            _onTerminalQueryResponse = nil
            _onTerminalQueryResponseOwner = nil
        }
        lock.unlock()
    }

    public var onOSC52WriteRequest: (@Sendable (OSC52WriteRequest) -> Void)? {
        get { lock.withLock { _onOSC52WriteRequest } }
        set { lock.withLock { _onOSC52WriteRequest = newValue } }
    }
    public var onDesktopNotification: (@Sendable (_ title: String?, _ body: String) -> Void)? {
        get { lock.withLock { _onDesktopNotification } }
        set { lock.withLock { _onDesktopNotification = newValue } }
    }
    public var onTriggerSendResponse: (@Sendable (String) -> Void)? {
        get { lock.withLock { _onTriggerSendResponse } }
        set {
            lock.lock()
            _onTriggerSendResponse = newValue
            _onTriggerSendResponseOwner = nil
            lock.unlock()
        }
    }
    public var onTerminalQueryResponse: (@Sendable (String) -> Void)? {
        get { lock.withLock { _onTerminalQueryResponse } }
        set {
            lock.lock()
            _onTerminalQueryResponse = newValue
            _onTerminalQueryResponseOwner = nil
            lock.unlock()
        }
    }
    public var isTriggerAutoResponseEnabled: (@Sendable () -> Bool)? {
        get { lock.withLock { _isTriggerAutoResponseEnabled } }
        set {
            lock.lock()
            _isTriggerAutoResponseEnabled = newValue
            _isTriggerAutoResponseEnabledOwner = nil
            lock.unlock()
        }
    }

    public static let maxUnclosedCSIChars: Int = 4096

    public struct RenderSnapshot: Sendable {
        public let isSynchronizedOutputActive: Bool
        public let screenLines: [String]?
        public let totalCommittedCount: Int64
        public let normalClearEpoch: Int64
        public let bufferCleared: Bool
        public let rewindWatermark: Int64?
        public let activeLine: String
        public let maxLines: Int
        public let willRestoreSnapshot: Bool
        public let canIncrementalRewind: Bool
        public let isCleared: Bool
        public let deltaLines: [String]
    }

    /// Atomically snapshots all render state under a single lock so the UI never observes
    /// torn `totalCommittedCount` / `tailLines` / `isClearPending` transitions.
    public func consumeRenderSnapshot(
        since lastCommittedIndex: Int64,
        renderedCommittedCount: Int,
        exitedAlternateScreen: Bool,
        snapshotLastCommitted: Int64?,
        snapshotClearEpoch: Int64?
    ) -> RenderSnapshot {
        lock.lock()
        defer { lock.unlock() }

        let syncActive = _isSynchronizedOutputActive
        if syncActive, let started = _syncOutputStartedAt,
           ContinuousClock.now - started >= Self.synchronizedOutputWatchdogTimeout {
            _isSynchronizedOutputActive = false
            _syncOutputStartedAt = nil
        }
        if _isSynchronizedOutputActive {
            return RenderSnapshot(
                isSynchronizedOutputActive: true,
                screenLines: nil,
                totalCommittedCount: _totalCommittedCount,
                normalClearEpoch: _normalClearEpoch,
                bufferCleared: false,
                rewindWatermark: nil,
                activeLine: "",
                maxLines: historyLimit,
                willRestoreSnapshot: false,
                canIncrementalRewind: false,
                isCleared: false,
                deltaLines: []
            )
        }

        if let grid = screen {
            return RenderSnapshot(
                isSynchronizedOutputActive: _isSynchronizedOutputActive,
                screenLines: grid.map { renderCellsToString($0) },
                totalCommittedCount: _totalCommittedCount,
                normalClearEpoch: _normalClearEpoch,
                bufferCleared: false,
                rewindWatermark: nil,
                activeLine: "",
                maxLines: historyLimit,
                willRestoreSnapshot: false,
                canIncrementalRewind: false,
                isCleared: false,
                deltaLines: []
            )
        }

        let currentTotal = _totalCommittedCount
        let clearEpoch = _normalClearEpoch
        let bufferCleared = _isClearPending
        _isClearPending = false
        let rewindWatermark = _minRewoundCommittedCount
        _minRewoundCommittedCount = nil
        let active = activeRenderedLines().joined(separator: "\n")

        let willRestoreSnapshot: Bool
        if exitedAlternateScreen,
           let snapLast = snapshotLastCommitted,
           let snapEpoch = snapshotClearEpoch,
           snapEpoch == clearEpoch,
           currentTotal >= snapLast,
           (currentTotal - snapLast) <= Int64(historyLimit) {
            willRestoreSnapshot = true
        } else {
            willRestoreSnapshot = false
        }

        let effectiveBufferCleared = willRestoreSnapshot ? false : bufferCleared
        let baseCommitted = willRestoreSnapshot ? (snapshotLastCommitted ?? lastCommittedIndex) : lastCommittedIndex
        let rewindTarget = min(currentTotal, rewindWatermark ?? currentTotal)
        let rewoundLines = (!effectiveBufferCleared && rewindTarget < baseCommitted) ? Int(baseCommitted - rewindTarget) : 0
        let canIncrementalRewind = (!exitedAlternateScreen || willRestoreSnapshot) && rewoundLines > 0 && rewoundLines <= renderedCommittedCount
        let isCleared = willRestoreSnapshot
            ? (rewindTarget < baseCommitted && !canIncrementalRewind)
            : (exitedAlternateScreen || bufferCleared || (rewindTarget < baseCommitted && !canIncrementalRewind))

        let effectiveStart: Int64
        if isCleared {
            effectiveStart = 0
        } else if canIncrementalRewind {
            effectiveStart = rewindTarget
        } else {
            effectiveStart = baseCommitted
        }

        var deltaLines: [String] = []
        if currentTotal > effectiveStart {
            let delta = Int(min(currentTotal - effectiveStart, Int64(historyLimit)))
            let actual = min(delta, count)
            if actual > 0 {
                deltaLines.reserveCapacity(actual)
                let startOffset = count - actual
                for i in startOffset..<count {
                    deltaLines.append(buffer[(head + i) % historyLimit])
                }
            }
        }

        return RenderSnapshot(
            isSynchronizedOutputActive: _isSynchronizedOutputActive,
            screenLines: nil,
            totalCommittedCount: currentTotal,
            normalClearEpoch: clearEpoch,
            bufferCleared: bufferCleared,
            rewindWatermark: rewindWatermark,
            activeLine: active,
            maxLines: historyLimit,
            willRestoreSnapshot: willRestoreSnapshot,
            canIncrementalRewind: canIncrementalRewind,
            isCleared: isCleared,
            deltaLines: deltaLines
        )
    }

    public func setTriggers(_ triggers: [Trigger]) {
        triggerEvaluator.setTriggers(triggers)
        let active = triggerEvaluator.hasActiveActionTriggers
        lock.withLock {
            hasActionTriggers = active
            if !active {
                pendingTriggerRawLines.removeAll(keepingCapacity: false)
                lastEvaluatedActiveTriggerLine = ""
            }
        }
    }

    public func resetTriggerCooldowns() {
        triggerEvaluator.resetCooldowns()
    }

    public static let synchronizedOutputWatchdogTimeout: Duration = .milliseconds(120)
    public static let maxUnclosedOSCChars: Int = 163_840
    
    public func setHistoryLimit(_ requestedLimit: Int) {
        lock.lock()
        let limit = max(1, requestedLimit)
        guard limit != historyLimit else { lock.unlock(); return }
        let retained = min(count, limit)
        let start = count - retained
        var resized = [String](repeating: "", count: limit)
        var resizedFlags = [Bool](repeating: false, count: limit)
        for offset in 0..<retained {
            let srcIndex = (head + start + offset) % historyLimit
            resized[offset] = buffer[srcIndex]
            resizedFlags[offset] = softWrappedFlags[srcIndex]
        }
        buffer = resized
        softWrappedFlags = resizedFlags
        historyLimit = limit
        count = retained
        head = 0
        _normalContentRevision += 1
        _normalClearEpoch += 1
        _isClearPending = true
        let update = _onUpdate
        lock.unlock()
        update?()
    }

    public init(maxLines: Int = 10_000) {
        self.historyLimit = max(1, maxLines)
        self.buffer = [String](repeating: "", count: self.historyLimit)
        self.softWrappedFlags = [Bool](repeating: false, count: self.historyLimit)
    }
    
    private var _totalCommittedCount: Int64 = 0
    private var _normalContentRevision: Int64 = 0
    private var _normalClearEpoch: Int64 = 0
    private var _minRewoundCommittedCount: Int64? = nil
    private var _isClearPending: Bool = false
    private var _isBellPending: Bool = false
    private var _isBracketedPasteEnabled: Bool = false
    private var _isSynchronizedOutputActive: Bool = false
    private var _syncOutputStartedAt: ContinuousClock.Instant? = nil

    public var normalContentRevision: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return _normalContentRevision
    }

    public var normalClearEpoch: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return _normalClearEpoch
    }

    /// Whether DEC synchronized output mode (?2026h) is currently active, auto-resetting past watchdog timeout.
    public var isSynchronizedOutputActive: Bool {
        isSynchronizedOutputActive(now: .now, timeout: Self.synchronizedOutputWatchdogTimeout)
    }

    public func isSynchronizedOutputActive(
        now: ContinuousClock.Instant,
        timeout: Duration = TerminalRingBuffer.synchronizedOutputWatchdogTimeout
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard _isSynchronizedOutputActive else { return false }
        if let startedAt = _syncOutputStartedAt, startedAt.duration(to: now) >= timeout {
            _isSynchronizedOutputActive = false
            _syncOutputStartedAt = nil
            return false
        }
        return true
    }
    
    /// Whether the remote shell has enabled bracketed paste mode (DEC private mode 2004)
    public var isBracketedPasteEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isBracketedPasteEnabled
    }
    
    /// Atomically consume and reset clear pending flag
    public func consumeClearFlag() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if _isClearPending {
            _isClearPending = false
            return true
        }
        return false
    }

    /// Atomically consume the lowest committed line index invalidated by normal-mode cursor rewind.
    public func consumeRewindCommittedIndex() -> Int64? {
        lock.lock()
        defer { lock.unlock() }
        let watermark = _minRewoundCommittedCount
        _minRewoundCommittedCount = nil
        return watermark
    }

    /// Atomically consume and reset pending terminal bell (\u{07}) flag
    public func consumeBellFlag() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if _isBellPending {
            _isBellPending = false
            return true
        }
        return false
    }
    
    /// Total lifetime committed line count (monotonically increasing)
    public var totalCommittedCount: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return _totalCommittedCount
    }
    
    /// Committed historical line count in circular window (capped at historyLimit)
    public var committedLineCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
    
    /// Current cursor column position (0-indexed) on the active line
    public var cursorColumn: Int {
        lock.lock()
        defer { lock.unlock() }
        if screen != nil { return screenColumn }
        if isEditingActiveLine {
            return cursorCol
        } else {
            return activeLineCols
        }
    }
    
    /// Map cell columns to the UTF-16 offset used by AppKit's text storage.
    public var activeCursorUTF16Offset: Int {
        lock.lock(); defer { lock.unlock() }
        if isEditingActiveLine {
            return activeCells.prefix(cursorCol).filter { !$0.isContinuation }.reduce(0) { $0 + String($1.char).utf16.count }
        }
        return activeLine.utf16.count
    }

    /// Current cursor position (row, column) in 0-indexed coordinates
    public var cursorPosition: (row: Int, column: Int) {
        lock.lock()
        defer { lock.unlock() }
        if screen != nil {
            return (screenRow, screenColumn)
        } else {
            return (0, isEditingActiveLine ? cursorCol : activeLineCols)
        }
    }

    /// Whether cursor visibility is suppressed by DECTCEM (\e[?25l)
    public var isCursorHidden: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isCursorHidden
    }
    
    /// Current in-progress active line text (e.g. prompt and typed characters)
    public var currentActiveLine: String {
        lock.lock()
        defer { lock.unlock() }
        return activeRenderedLines().joined(separator: "\n")
    }
    
    /// Return committed lines from start index to count
    public func committedLines(from start: Int, count requestedCount: Int) -> [String] {
        lines(from: start, count: requestedCount)
    }
    
    /// Return the most recent N committed lines in chronological order
    public func tailLines(count requestedCount: Int) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        
        guard requestedCount > 0 else { return [] }
        let fetchCount = min(requestedCount, count)
        guard fetchCount > 0 else { return [] }
        var result = [String]()
        result.reserveCapacity(fetchCount)
        let startOffset = count - fetchCount
        for i in 0..<fetchCount {
            let index = (head + startOffset + i) % historyLimit
            result.append(buffer[index])
        }
        return result
    }
    
    private struct StreamCallbackDelivery {
        let updateHandler: (@Sendable () -> Void)?
        let osc52Handler: (@Sendable (OSC52WriteRequest) -> Void)?
        let osc52Requests: [OSC52WriteRequest]
        let desktopNotificationHandler: (@Sendable (_ title: String?, _ body: String) -> Void)?
        let desktopNotifications: [OSCDesktopNotification]
        let triggerResponseHandler: (@Sendable (String) -> Void)?
        let linesForTriggers: [String]
        let autoResponseGate: (@Sendable () -> Bool)?
        let hasResponseHandler: Bool
        let queryResponseHandler: (@Sendable (String) -> Void)?
        let queryResponses: [String]
        let shellCompletions: [@Sendable () -> Void]
        let windowTitleHandler: (@Sendable (String?) -> Void)?
        let windowTitleChanges: [String?]
    }

    private func deliverStreamCallbacks(_ delivery: StreamCallbackDelivery) {
        for completion in delivery.shellCompletions {
            completion()
        }

        if let windowTitleHandler = delivery.windowTitleHandler, !delivery.windowTitleChanges.isEmpty {
            for title in delivery.windowTitleChanges {
                windowTitleHandler(title)
            }
        }

        if let queryResponseHandler = delivery.queryResponseHandler, !delivery.queryResponses.isEmpty {
            for response in delivery.queryResponses {
                queryResponseHandler(response)
            }
        }

        var notificationsToDeliver = delivery.desktopNotifications
        var triggerResponses: [String] = []
        if !delivery.linesForTriggers.isEmpty {
            let allowAutoResponse = delivery.autoResponseGate?() ?? delivery.hasResponseHandler
            for rawLine in delivery.linesForTriggers {
                let plainLine = rawLine.contains("\u{1B}") ? vtParser.parseANSI(rawLine).map(\.text).joined() : rawLine
                guard !plainLine.isEmpty else { continue }
                let events = triggerEvaluator.evaluateActions(in: plainLine, allowAutoResponse: allowAutoResponse)
                for event in events {
                    switch event.trigger.action {
                    case .notify(let title):
                        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
                        notificationsToDeliver.append(
                            OSCDesktopNotification(title: cleanTitle.isEmpty ? nil : cleanTitle, body: plainLine)
                        )
                    case .sendResponse(let responseText):
                        if !responseText.isEmpty {
                            triggerResponses.append(responseText)
                        }
                    case .highlight:
                        break
                    }
                }
            }
        }

        if let osc52Handler = delivery.osc52Handler, !delivery.osc52Requests.isEmpty {
            for request in delivery.osc52Requests {
                osc52Handler(request)
            }
        }
        if let desktopNotificationHandler = delivery.desktopNotificationHandler, !notificationsToDeliver.isEmpty {
            for notification in notificationsToDeliver {
                desktopNotificationHandler(notification.title, notification.body)
            }
        }
        if let triggerResponseHandler = delivery.triggerResponseHandler, !triggerResponses.isEmpty {
            for response in triggerResponses {
                triggerResponseHandler(response)
            }
        }
        delivery.updateHandler?()
    }

    /// Decode raw PTY bytes without corrupting characters split across reads.
    /// Releases `streamLock` before invoking any external callbacks to avoid lock-order deadlocks with `finishStream()`.
    public func appendData(_ data: Data) {
        streamLock.lock()
        let text = streamDecoder.decode(data)
        guard !text.isEmpty else {
            streamLock.unlock()
            return
        }
        let (updateOnly, delivery) = appendStreamStateLocked(text)
        streamLock.unlock()
        if let delivery {
            deliverStreamCallbacks(delivery)
        } else {
            updateOnly?()
        }
    }

    public func finishStream() {
        streamLock.lock()
        let text = streamDecoder.finish()
        guard !text.isEmpty else {
            streamLock.unlock()
            return
        }
        let (updateOnly, delivery) = appendStreamStateLocked(text)
        streamLock.unlock()
        if let delivery {
            deliverStreamCallbacks(delivery)
        } else {
            updateOnly?()
        }
    }

    /// Fast zero-split ASCII path for normal-mode default-styled chunks. Returns `true` if handled.
    private func tryAppendPlainASCIIFastLocked(_ text: String) -> Bool {
        return text.utf8.withContiguousStorageIfAvailable { buf -> Bool in
            let len = buf.count
            if len == 0 { return true }
            let cols = max(1, screenColumns)

            // Ultra-fast single-byte keystroke path (zero allocations, zero split)
            if len == 1 {
                let b = buf[0]
                if b == 10 {
                    _normalContentRevision += 1
                    commitActiveLine(softWrapped: false)
                    return true
                }
                if b >= 32 && b < 127 {
                    _normalContentRevision += 1
                    if activeLineCols >= cols {
                        commitActiveLine(softWrapped: true)
                    }
                    activeLine.append(text)
                    activeLineCols += 1
                    return true
                }
                return false
            }

            // Validate every byte is printable ASCII or LF before mutating state
            var checkIdx = 0
            while checkIdx < len {
                let b = buf[checkIdx]
                if b != 10 && (b < 32 || b >= 127) {
                    return false
                }
                checkIdx += 1
            }

            _normalContentRevision += 1
            var segStart = 0
            var i = 0
            while i <= len {
                let isNewline = (i < len && buf[i] == 10)
                if isNewline || i == len {
                    let segLen = i - segStart
                    if segLen > 0 {
                        if activeLineCols + segLen <= cols {
                            activeLine.append(String(decoding: UnsafeBufferPointer(rebasing: buf[segStart..<i]), as: UTF8.self))
                            activeLineCols += segLen
                        } else {
                            var cursor = segStart
                            while cursor < i {
                                if activeLineCols >= cols {
                                    commitActiveLine(softWrapped: true)
                                }
                                let available = max(1, cols - activeLineCols)
                                let end = min(i, cursor + available)
                                activeLine.append(String(decoding: UnsafeBufferPointer(rebasing: buf[cursor..<end]), as: UTF8.self))
                                activeLineCols += (end - cursor)
                                cursor = end
                            }
                        }
                    }
                    if isNewline {
                        commitActiveLine(softWrapped: false)
                    }
                    segStart = i + 1
                }
                i += 1
            }
            return true
        } ?? false
    }

    /// Append streaming raw output from terminal PTY
    public func appendStream(_ text: String) {
        let (updateOnly, delivery) = appendStreamStateLocked(text)
        if let delivery {
            deliverStreamCallbacks(delivery)
        } else {
            updateOnly?()
        }
    }

    private func appendStreamStateLocked(_ text: String) -> ((@Sendable () -> Void)?, StreamCallbackDelivery?) {
        lock.lock()

        // Ultra-fast single-byte printable ASCII keystroke path (works both on plain active lines
        // and on ANSI-styled prompts where `isEditingActiveLine == true`).
        if _isAutoWrapEnabled, screen == nil, pendingSequence.isEmpty, text.utf8.count == 1,
           let byte = text.utf8.first, byte >= 0x20 && byte < 0x7F,
           (!isEditingActiveLine || cursorCol <= 0 || cursorCol > activeCells.count
            || (activeCells[cursorCol - 1].char.unicodeScalars.first?.value ?? 0) < 0x0600) {
            let cols = max(1, screenColumns)
            if !isEditingActiveLine && currentStyle.isDefault {
                if activeLineCols >= cols {
                    commitActiveLine(softWrapped: true)
                }
                activeLine.append(text)
                activeLineCols += 1
                _normalContentRevision += 1
            } else {
                if !isEditingActiveLine {
                    ensureEditingMode()
                }
                if cursorCol >= cols {
                    wrapActiveEditingLine()
                }
                let cell = styledCell(Character(UnicodeScalar(byte)))
                if cursorCol == activeCells.count {
                    activeCells.append(cell)
                } else {
                    while activeCells.count <= cursorCol {
                        activeCells.append(TerminalCell(char: " "))
                    }
                    clearGlyph(in: &activeCells, at: cursorCol)
                    activeCells[cursorCol] = cell
                }
                cursorCol += 1
                _normalContentRevision += 1
            }
            let updateHandler = _onUpdate
            if !hasActionTriggers {
                lock.unlock()
                return (updateHandler, nil)
            }
            var linesForTriggers: [String] = []
            if !pendingTriggerRawLines.isEmpty {
                linesForTriggers = pendingTriggerRawLines
                pendingTriggerRawLines.removeAll(keepingCapacity: true)
            }
            let activeText = activeRenderedLines().last ?? ""
            if !activeText.isEmpty && activeText != lastEvaluatedActiveTriggerLine {
                linesForTriggers.append(activeText)
                lastEvaluatedActiveTriggerLine = activeText
            }
            if linesForTriggers.isEmpty {
                lock.unlock()
                return (updateHandler, nil)
            }
            let delivery = StreamCallbackDelivery(
                updateHandler: updateHandler,
                osc52Handler: nil,
                osc52Requests: [],
                desktopNotificationHandler: _onDesktopNotification,
                desktopNotifications: [],
                triggerResponseHandler: _onTriggerSendResponse,
                linesForTriggers: linesForTriggers,
                autoResponseGate: _isTriggerAutoResponseEnabled,
                hasResponseHandler: _onTriggerSendResponse != nil,
                queryResponseHandler: nil,
                queryResponses: [],
                shellCompletions: [],
                windowTitleHandler: nil,
                windowTitleChanges: []
            )
            lock.unlock()
            return (nil, delivery)
        }

        // Ordinary ASCII log chunks and single-byte keystrokes can be committed without
        // allocating callback arrays or running the full VT state machine.
        if _isAutoWrapEnabled, screen == nil, pendingSequence.isEmpty, !isEditingActiveLine, currentStyle.isDefault,
           tryAppendPlainASCIIFastLocked(text) {
            let updateHandler = _onUpdate
            if !hasActionTriggers {
                lock.unlock()
                return (updateHandler, nil)
            }
            var linesForTriggers: [String] = []
            if !pendingTriggerRawLines.isEmpty {
                linesForTriggers = pendingTriggerRawLines
                pendingTriggerRawLines.removeAll(keepingCapacity: true)
            }
            let activeText = activeLine
            if !activeText.isEmpty && activeText != lastEvaluatedActiveTriggerLine {
                linesForTriggers.append(activeText)
                lastEvaluatedActiveTriggerLine = activeText
            }
            if linesForTriggers.isEmpty {
                lock.unlock()
                return (updateHandler, nil)
            }
            let delivery = StreamCallbackDelivery(
                updateHandler: updateHandler,
                osc52Handler: nil,
                osc52Requests: [],
                desktopNotificationHandler: _onDesktopNotification,
                desktopNotifications: [],
                triggerResponseHandler: _onTriggerSendResponse,
                linesForTriggers: linesForTriggers,
                autoResponseGate: _isTriggerAutoResponseEnabled,
                hasResponseHandler: _onTriggerSendResponse != nil,
                queryResponseHandler: nil,
                queryResponses: [],
                shellCompletions: [],
                windowTitleHandler: nil,
                windowTitleChanges: []
            )
            lock.unlock()
            return (nil, delivery)
        }

        var osc52Requests: [OSC52WriteRequest] = []
        var desktopNotifications: [OSCDesktopNotification] = []
        var linesForTriggers: [String] = []
        var queryResponses: [String] = []
        var deferredShellCompletions: [@Sendable () -> Void] = []
        var windowTitleChanges: [String?] = []

        processStreamStateMachineLocked(
            text,
            osc52Requests: &osc52Requests,
            desktopNotifications: &desktopNotifications,
            queryResponses: &queryResponses,
            deferredShellCompletions: &deferredShellCompletions,
            windowTitleChanges: &windowTitleChanges
        )

        if hasActionTriggers && screen == nil {
            if !pendingTriggerRawLines.isEmpty {
                linesForTriggers.append(contentsOf: pendingTriggerRawLines)
                pendingTriggerRawLines.removeAll(keepingCapacity: true)
            }
            let activeText = activeRenderedLines().last ?? ""
            if !activeText.isEmpty && activeText != lastEvaluatedActiveTriggerLine {
                linesForTriggers.append(activeText)
                lastEvaluatedActiveTriggerLine = activeText
            }
        }
        let updateHandler = _onUpdate
        let hasDeferredWork = !osc52Requests.isEmpty
            || !desktopNotifications.isEmpty
            || !linesForTriggers.isEmpty
            || !queryResponses.isEmpty
            || !deferredShellCompletions.isEmpty
            || !windowTitleChanges.isEmpty

        if !hasDeferredWork {
            lock.unlock()
            return (updateHandler, nil)
        }

        let delivery = StreamCallbackDelivery(
            updateHandler: updateHandler,
            osc52Handler: _onOSC52WriteRequest,
            osc52Requests: osc52Requests,
            desktopNotificationHandler: _onDesktopNotification,
            desktopNotifications: desktopNotifications,
            triggerResponseHandler: _onTriggerSendResponse,
            linesForTriggers: linesForTriggers,
            autoResponseGate: _isTriggerAutoResponseEnabled,
            hasResponseHandler: _onTriggerSendResponse != nil,
            queryResponseHandler: _onTerminalQueryResponse,
            queryResponses: queryResponses,
            shellCompletions: deferredShellCompletions,
            windowTitleHandler: _onWindowTitleChanged,
            windowTitleChanges: windowTitleChanges
        )
        lock.unlock()
        return (nil, delivery)
    }

    private func processStreamStateMachineLocked(
        _ text: String,
        osc52Requests: inout [OSC52WriteRequest],
        desktopNotifications: inout [OSCDesktopNotification],
        queryResponses: inout [String],
        deferredShellCompletions: inout [@Sendable () -> Void],
        windowTitleChanges: inout [String?]
    ) {
        var fullText = text
        if !pendingSequence.isEmpty {
            fullText = pendingSequence + fullText
            pendingSequence = ""
        }
        var i = fullText.startIndex
        while i < fullText.endIndex {
            let ch = fullText[i]
            if ch == "\r\n" || ch == "\n" {
                if screen != nil {
                    if ch == "\r\n" { screenColumn = 0 }
                    screenNewline()
                } else { commitActiveLine(softWrapped: false) }
                i = fullText.index(after: i)
                continue
            } else if ch == "\r" {
                if screen != nil { screenColumn = 0; i = fullText.index(after: i); continue }
                ensureEditingMode()
                cursorCol = 0
                i = fullText.index(after: i)
                continue
            } else if ch == "\u{08}" { // Backspace (BS) - moves cursor left without deletion
                if screen != nil { screenColumn = max(0, screenColumn - 1); i = fullText.index(after: i); continue }
                ensureEditingMode()
                cursorCol = max(0, cursorCol - 1)
                i = fullText.index(after: i)
                continue
            } else if ch == "\t" { // Tab - jump to next configured tab stop (or right margin)
                let cols = max(1, screenColumns)
                if screen != nil {
                    screenColumn = tabStops.nextStop(after: screenColumn, limit: cols) ?? max(0, cols - 1)
                    _screenRevision += 1
                    i = fullText.index(after: i)
                    continue
                }
                ensureEditingMode()
                let nextTab: Int
                if let stop = tabStops.nextStop(after: cursorCol, limit: cols) {
                    nextTab = stop
                } else if hasCustomTabStops || !_isAutoWrapEnabled {
                    nextTab = max(0, cols - 1)
                } else {
                    nextTab = cols
                }
                while cursorCol < nextTab {
                    if cursorCol >= activeCells.count {
                        putCell(styledCell(" "))
                    } else {
                        cursorCol += 1
                    }
                }
                i = fullText.index(after: i)
                continue
            } else if ch == "\u{07}" { // Bell
                _isBellPending = true
                i = fullText.index(after: i)
                continue
            } else if ch == "\u{001B}" { // ESC sequence
                let escapeStart = i
                let next = fullText.index(after: i)
                if next == fullText.endIndex {
                    pendingSequence = String(fullText[escapeStart...])
                    break
                }
                
                let nextChar = fullText[next]
                if nextChar == "[" { // CSI Sequence
                    var j = fullText.index(after: next)
                    var csiParam = ""
                    var hasIntermediates = false
                    var intermediateCount = 0
                    var firstIntermediate: UInt8 = 0
                    var foundFinal = false
                    while j < fullText.endIndex {
                        let c = fullText[j]
                        let ascii = c.asciiValue ?? 0
                        if ascii >= 0x30 && ascii <= 0x3F { // Parameter bytes
                            if hasIntermediates { break }
                            csiParam.append(c)
                            j = fullText.index(after: j)
                        } else if ascii >= 0x20 && ascii <= 0x2F { // Intermediate bytes
                            hasIntermediates = true
                            intermediateCount += 1
                            if intermediateCount == 1 { firstIntermediate = ascii }
                            j = fullText.index(after: j)
                        } else if ascii >= 0x40 && ascii <= 0x7E { // Final byte
                            foundFinal = true
                            break
                        } else {
                            break
                        }
                    }
                    if !foundFinal {
                        if j == fullText.endIndex {
                            let candidate = String(fullText[escapeStart...])
                            if candidate.count <= Self.maxUnclosedCSIChars {
                                pendingSequence = candidate
                            }
                            break
                        }
                        i = j
                        continue
                    }
                    
                    let finalChar = fullText[j]
                    if csiParam.isEmpty && intermediateCount == 1 && firstIntermediate == 0x21 && finalChar == "p" {
                        softResetTerminalState()
                    } else if csiParam.hasPrefix("?") {
                        if !handleKittyOrModifyOtherKeysCSI(finalChar: finalChar, param: csiParam, hasIntermediates: hasIntermediates, queryResponses: &queryResponses) {
                            handleDECPrivateMode(finalChar: finalChar, param: csiParam)
                        }
                    } else if csiParam.hasPrefix(">") || csiParam.hasPrefix("<") || csiParam.hasPrefix("=") || hasIntermediates {
                        if !handleKittyOrModifyOtherKeysCSI(finalChar: finalChar, param: csiParam, hasIntermediates: hasIntermediates, queryResponses: &queryResponses) {
                            // DA2 (CSI > c or CSI > 0 c)
                            if !hasIntermediates && finalChar == "c" && (csiParam == ">" || csiParam == ">0") {
                                queryResponses.append("\u{1B}[>0;10;1c")
                            }
                        }
                    } else if finalChar == "c" && (csiParam.isEmpty || csiParam == "0") {
                        // DA1 (Primary Device Attributes) — also acts as the Kitty keyboard probe terminator (`\e[?u\e[c`)
                        queryResponses.append("\u{1B}[?62;22c")
                    } else if finalChar == "n" && (csiParam == "5" || csiParam == "6") {
                        // DSR (5n: Device Status OK) / CPR (6n: Cursor Position Report)
                        if csiParam == "5" {
                            queryResponses.append("\u{1B}[0n")
                        } else {
                            let row1Based: Int
                            let col1Based: Int
                            if screen != nil {
                                row1Based = max(1, screenRow + 1)
                                col1Based = max(1, screenColumn + 1)
                            } else {
                                row1Based = max(1, min(screenRows, count + 1))
                                col1Based = max(1, cursorCol + 1)
                            }
                            queryResponses.append("\u{1B}[\(row1Based);\(col1Based)R")
                        }
                    } else if screen != nil {
                        handleScreenCSI(finalChar: finalChar, param: csiParam)
                    } else if finalChar == "m" {
                        var style = currentStyle
                        style.apply(param: csiParam)
                        currentStyle = style
                    } else {
                        ensureEditingMode()
                        handleCSI(finalChar: finalChar, param: csiParam)
                    }
                    i = fullText.index(after: j)
                    continue
                } else if "P^_X".contains(nextChar) {
                    // DCS/PM/APC/SOS payloads are controls, never visible terminal text.
                    let payloadStart = fullText.index(after: next)
                    if let terminator = fullText.range(of: "\u{1B}\\", range: payloadStart..<fullText.endIndex) {
                        i = terminator.upperBound
                        continue
                    }
                    if fullText.distance(from: payloadStart, to: fullText.endIndex) > Self.maxUnclosedOSCChars {
                        var dropEnd = payloadStart
                        while dropEnd < fullText.endIndex && fullText[dropEnd] != "\n" && fullText[dropEnd] != "\r\n" {
                            dropEnd = fullText.index(after: dropEnd)
                        }
                        i = dropEnd
                        continue
                    }
                    pendingSequence = String(fullText[escapeStart...])
                    break
                } else if nextChar == "c" {
                    let hadWindowTitle = (_windowTitle != nil)
                    resetTerminalState()
                    if hadWindowTitle {
                        windowTitleChanges.append(nil)
                    }
                    i = fullText.index(after: next)
                    continue
                } else if nextChar == "]" { // OSC Sequence
                    let payloadStart = fullText.index(after: next)
                    var j = payloadStart
                    var oscLen = 0
                    var exceededOscCap = false
                    while j < fullText.endIndex && fullText[j] != "\u{0007}" && fullText[j] != "\u{001B}" {
                        j = fullText.index(after: j)
                        oscLen += 1
                        if oscLen > Self.maxUnclosedOSCChars {
                            exceededOscCap = true
                            break
                        }
                    }
                    if exceededOscCap {
                        // Drop oversized unclosed OSC stream through end of payload/line so trailing bytes never print as text.
                        while j < fullText.endIndex && fullText[j] != "\u{0007}" && fullText[j] != "\n" && fullText[j] != "\r\n" {
                            if fullText[j] == "\u{001B}" {
                                let afterEsc = fullText.index(after: j)
                                if afterEsc < fullText.endIndex && fullText[afterEsc] == "\\" {
                                    j = fullText.index(after: afterEsc)
                                }
                                break
                            }
                            j = fullText.index(after: j)
                        }
                        if j < fullText.endIndex && fullText[j] == "\u{0007}" {
                            j = fullText.index(after: j)
                        }
                        i = j
                        continue
                    }
                    let payloadEnd = j
                    var oscAbortedByNewESC = false
                    if j < fullText.endIndex && fullText[j] == "\u{001B}" {
                        let afterEsc = fullText.index(after: j)
                        if afterEsc < fullText.endIndex && fullText[afterEsc] == "\\" {
                            j = afterEsc
                        } else if afterEsc == fullText.endIndex {
                            pendingSequence = String(fullText[escapeStart...])
                            break
                        } else {
                            oscAbortedByNewESC = true
                        }
                    }
                    if j == fullText.endIndex {
                        pendingSequence = String(fullText[escapeStart...])
                        break
                    }
                    if oscAbortedByNewESC {
                        i = j
                        continue
                    }
                    let oscPayload = String(fullText[payloadStart..<payloadEnd])
                    if oscPayload.hasPrefix("0;") || oscPayload.hasPrefix("2;") {
                        let sanitizedTitle = Self.sanitizeWindowTitle(String(oscPayload.dropFirst(2)))
                        if _windowTitle != sanitizedTitle {
                            _windowTitle = sanitizedTitle
                            windowTitleChanges.append(sanitizedTitle)
                        }
                    } else if oscPayload.hasPrefix("52;") {
                        if let request = OSC52Parser.parse(payload: String(oscPayload.dropFirst(3))) {
                            osc52Requests.append(request)
                        }
                    } else if oscPayload.hasPrefix("9;") || oscPayload.hasPrefix("777;") {
                        if let notification = OSCNotificationParser.parse(payload: oscPayload) {
                            desktopNotifications.append(notification)
                        }
                    } else if oscPayload.hasPrefix("8;") {
                        let parsedLink = VTParser.parseOSC8LinkURI(oscPayload)
                        if parsedLink.isOSC8 {
                            currentStyle.linkURI = parsedLink.uri
                        }
                    } else {
                        let currentActive = isEditingActiveLine ? renderCellsToString(activeCells) : activeLine
                        var fallbackLine: String? = nil
                        if oscPayload.hasPrefix("133;"),
                           currentActive.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                           let cmdLine = shellIntegration.activeCommandLineIndex {
                            let oldestLifetime = Int(_totalCommittedCount) - count
                            if cmdLine >= oldestLifetime && cmdLine < Int(_totalCommittedCount) {
                                fallbackLine = buffer[(head + (cmdLine - oldestLifetime)) % historyLimit]
                            }
                        }
                        if let completion = shellIntegration.handleOSCPayloadDeferred(
                            oscPayload,
                            currentLineIndex: Int(_totalCommittedCount),
                            activeLineText: currentActive,
                            fallbackCommandLineText: fallbackLine
                        ) {
                            deferredShellCompletions.append(completion)
                        }
                    }
                    i = fullText.index(after: j)
                    continue
                } else if "()*+-./%# ".contains(nextChar) {
                    // Charset designation has a third byte; it can arrive in another PTY packet.
                    let designator = fullText.index(after: next)
                    if designator == fullText.endIndex {
                        pendingSequence = String(fullText[escapeStart...])
                        break
                    }
                    i = fullText.index(after: designator)
                    continue
                } else {
                    // 2-byte escape sequence (e.g. ESC H, ESC M, ESC =, ESC >, ESC 7, ESC 8)
                    // Consume both bytes so the second byte does not print as garbage
                    if nextChar == "H" {
                        let currentCol = (screen != nil) ? screenColumn : (isEditingActiveLine ? cursorCol : activeLineCols)
                        let clampedCol = min(max(0, currentCol), max(0, screenColumns - 1))
                        tabStops.set(at: clampedCol)
                        hasCustomTabStops = true
                    } else if screen != nil {
                        switch nextChar {
                        case "7": savedScreenPosition = (screenRow, screenColumn)
                        case "8":
                            if let savedScreenPosition {
                                screenRow = min(screenRows - 1, max(0, savedScreenPosition.0))
                                screenColumn = min(screenColumns - 1, max(0, savedScreenPosition.1))
                                _screenRevision += 1
                            }
                        case "M":
                            if screenRow == scrollTop, var grid = screen {
                                grid.remove(at: scrollBottom)
                                grid.insert([], at: scrollTop)
                                screen = grid
                            } else {
                                screenRow = max(0, screenRow - 1)
                            }
                            _screenRevision += 1
                        case "D": screenNewline()
                        case "E": screenColumn = 0; screenNewline()
                        default: break
                        }
                    } else if nextChar == "M" && count > 0 {
                        ensureEditingMode()
                        moveNormalCursorUp(1)
                    }
                    i = fullText.index(after: next)
                    continue
                }
            } else {
                if let ascii = ch.asciiValue, ascii < 32 || ascii == 0x7F {
                    i = fullText.index(after: i)
                    continue
                }
                if screen != nil {
                    screenPut(styledCell(ch))
                    i = fullText.index(after: i)
                    continue
                }
                if isEditingActiveLine || !_isAutoWrapEnabled {
                    if !isEditingActiveLine { ensureEditingMode() }
                    putCell(styledCell(ch))
                } else if currentStyle != SGRStyle(foreground: nil, index: nil, bold: false) {
                    ensureEditingMode()
                    putCell(styledCell(ch))
                } else {
                    let width = TerminalCharacterWidth.columns(ch)
                    if width == 0 {
                        ensureEditingMode()
                        putCell(styledCell(ch))
                    } else {
                        let cols = max(1, screenColumns)
                        if width <= cols && activeLineCols + width > cols {
                            commitActiveLine(softWrapped: true)
                        }
                        activeLine.append(ch)
                        activeLineCols += width
                    }
                }
                _normalContentRevision += 1
                i = fullText.index(after: i)
            }
        }
    }
    
    private func parseLineToCells(_ line: String) -> [TerminalCell] {
        guard !line.isEmpty else { return [] }
        var cells: [TerminalCell] = []
        let spans = vtParser.parseANSI(line)
        for span in spans {
            for c in span.text {
                var cell = TerminalCell(char: c, fgHex: span.foregroundColorHex, isBold: span.isBold, ansiColorIndex: span.ansiColorIndex)
                cell.extraStyle.background = span.backgroundColorHex
                cell.extraStyle.backgroundIndex = span.backgroundANSIColorIndex
                cell.extraStyle.dim = span.isDim
                cell.extraStyle.italic = span.isItalic
                cell.extraStyle.underline = span.isUnderlined
                cell.extraStyle.strikethrough = span.isStrikethrough
                cell.extraStyle.inverse = span.isInverse
                cell.extraStyle.linkURI = span.linkURI
                cells.append(cell)
                if TerminalCharacterWidth.columns(c) == 2 {
                    var continuation = TerminalCell(char: " ")
                    continuation.isContinuation = true
                    cells.append(continuation)
                }
            }
        }
        return cells
    }

    private func ensureEditingMode() {
        guard !isEditingActiveLine else { return }
        isEditingActiveLine = true
        activeCells = parseLineToCells(activeLine)
        activeLine = ""
        activeLineCols = 0
        cursorCol = activeCells.count
    }

    private func moveNormalCursorUp(_ lines: Int) {
        let steps = min(max(1, lines), count, max(1, screenRows - 1))
        guard steps > 0 else { return }
        _normalContentRevision += 1
        _normalClearEpoch += 1
        for _ in 0..<steps {
            belowActiveRows.insert(activeCells, at: 0)
            belowActiveSoftWrapped.insert(activeLineSoftWrapped, at: 0)
            let lastIndex = (head + count - 1) % historyLimit
            let popped = buffer[lastIndex]
            let poppedSoft = softWrappedFlags[lastIndex]
            buffer[lastIndex] = ""
            softWrappedFlags[lastIndex] = false
            count -= 1
            _totalCommittedCount -= 1
            _minRewoundCommittedCount = min(_minRewoundCommittedCount ?? _totalCommittedCount, _totalCommittedCount)
            activeCells = parseLineToCells(popped)
            activeLineSoftWrapped = poppedSoft
        }
    }

    private func moveNormalCursorDown(_ lines: Int) {
        let steps = min(max(1, lines), belowActiveRows.count)
        guard steps > 0 else { return }
        _normalContentRevision += 1
        _normalClearEpoch += 1
        for _ in 0..<steps {
            commitFastLine(renderCellsToString(activeCells, trimAfterColumn: 0), softWrapped: activeLineSoftWrapped)
            activeCells = belowActiveRows.removeFirst()
            activeLineSoftWrapped = belowActiveSoftWrapped.isEmpty ? false : belowActiveSoftWrapped.removeFirst()
        }
    }

    private func activeRenderedLines() -> [String] {
        guard isEditingActiveLine else {
            return activeLine.isEmpty ? [] : [activeLine]
        }
        let first = renderCellsToString(activeCells, trimAfterColumn: cursorCol)
        var below = belowActiveRows.map { renderCellsToString($0, trimAfterColumn: 0) }
        while let last = below.last, last.isEmpty {
            below.removeLast()
        }
        if !below.isEmpty {
            return [first] + below
        }
        return first.isEmpty ? [] : [first]
    }
    
    /// Clear a whole wide glyph if either of its cells is overwritten.
    private func eraseScreenCells(_ cells: inout [TerminalCell], from start: Int, through end: Int) {
        while cells.count < end { cells.append(TerminalCell(char: " ")) }
        for column in start..<end {
            clearGlyph(in: &cells, at: column)
            cells[column] = styledEraseCell()
        }
    }

    private func normalizeWideCells(_ cells: inout [TerminalCell]) {
        for index in cells.indices {
            if cells[index].isContinuation {
                if index == 0 || TerminalCharacterWidth.columns(cells[index - 1].char) != 2 {
                    cells[index] = TerminalCell(char: " ")
                }
            } else if TerminalCharacterWidth.columns(cells[index].char) == 2 {
                if index + 1 == cells.count || !cells[index + 1].isContinuation {
                    cells[index] = TerminalCell(char: " ")
                }
            }
        }
    }

    private func clearGlyph(in cells: inout [TerminalCell], at column: Int) {
        guard column >= 0 && column < cells.count else { return }
        if cells[column].isContinuation && column > 0 { cells[column - 1] = TerminalCell(char: " ") }
        if column + 1 < cells.count && cells[column + 1].isContinuation { cells[column + 1] = TerminalCell(char: " ") }
        cells[column] = TerminalCell(char: " ")
    }

    private func appendedGrapheme(_ character: Character, in cells: [TerminalCell], column: Int) -> (index: Int, character: Character, oldWidth: Int, newWidth: Int)? {
        var previous = column - 1
        guard previous >= 0, previous < cells.count else { return nil }
        if cells[previous].isContinuation { previous -= 1 }
        guard previous >= 0 else { return nil }
        // Printable ASCII never merges with a preceding ASCII / pre-0x0600 character per UAX #29.
        if let ascii = character.asciiValue, ascii >= 0x20 && ascii < 0x7F,
           let prevFirst = cells[previous].char.unicodeScalars.first, prevFirst.value < 0x0600 {
            return nil
        }
        let joined = String(cells[previous].char) + String(character)
        guard joined.count == 1, let merged = joined.first else { return nil }
        let oldWidth = column - previous
        return (previous, merged, oldWidth, TerminalCharacterWidth.columns(merged))
    }

    private func writeCell(_ cell: TerminalCell, into cells: inout [TerminalCell], column: Int) -> Int {
        let width = TerminalCharacterWidth.columns(cell.char)
        if let merged = appendedGrapheme(cell.char, in: cells, column: column) {
            if merged.newWidth > merged.oldWidth {
                while cells.count <= merged.index + 1 { cells.append(TerminalCell(char: " ")) }
                clearGlyph(in: &cells, at: merged.index + 1)
                var continuation = TerminalCell(char: " ")
                continuation.isContinuation = true
                cells[merged.index + 1] = continuation
            } else if merged.newWidth < merged.oldWidth {
                if merged.index + 1 < cells.count && cells[merged.index + 1].isContinuation {
                    cells[merged.index + 1] = TerminalCell(char: " ")
                }
            }
            cells[merged.index].char = merged.character
            return merged.newWidth - merged.oldWidth
        }
        if width == 0 {
            var previous = min(column - 1, cells.count - 1)
            if previous >= 0 && cells[previous].isContinuation { previous -= 1 }
            if previous >= 0, let combined = (String(cells[previous].char) + String(cell.char)).first { cells[previous].char = combined }
            return 0
        }
        while cells.count < column + width { cells.append(TerminalCell(char: " ")) }
        for offset in 0..<width { clearGlyph(in: &cells, at: column + offset) }
        cells[column] = cell
        if width == 2 {
            var continuation = TerminalCell(char: " ")
            continuation.isContinuation = true
            cells[column + 1] = continuation
        }
        return width
    }

    private func wrapActiveEditingLine() {
        let cols = max(1, screenColumns)
        let line = renderCellsToString(activeCells, trimAfterColumn: min(cursorCol, cols))
        commitFastLine(line, softWrapped: true)
        if !belowActiveRows.isEmpty {
            activeCells = belowActiveRows.removeFirst()
            activeLineSoftWrapped = belowActiveSoftWrapped.isEmpty ? false : belowActiveSoftWrapped.removeFirst()
        } else {
            activeCells.removeAll(keepingCapacity: true)
            activeLineSoftWrapped = false
        }
        cursorCol = 0
    }

    private func putCell(_ cell: TerminalCell) {
        let cols = max(1, screenColumns)
        if let ascii = cell.char.asciiValue, ascii >= 0x20 && ascii < 0x7F {
            let prevIdx = cursorCol - 1
            let safeFastASCII = prevIdx < 0 || prevIdx >= activeCells.count
                || ((activeCells[prevIdx].char.unicodeScalars.first?.value ?? 0) < 0x0600)
            if safeFastASCII {
                if !_isAutoWrapEnabled {
                    let targetCol = min(cursorCol, max(0, cols - 1))
                    if targetCol == activeCells.count {
                        activeCells.append(cell)
                    } else {
                        while activeCells.count <= targetCol {
                            activeCells.append(TerminalCell(char: " "))
                        }
                        clearGlyph(in: &activeCells, at: targetCol)
                        activeCells[targetCol] = cell
                    }
                    cursorCol = min(targetCol + 1, max(0, cols - 1))
                    return
                }
                if cursorCol >= cols {
                    wrapActiveEditingLine()
                }
                if cursorCol == activeCells.count {
                    activeCells.append(cell)
                } else {
                    while activeCells.count <= cursorCol {
                        activeCells.append(TerminalCell(char: " "))
                    }
                    clearGlyph(in: &activeCells, at: cursorCol)
                    activeCells[cursorCol] = cell
                }
                cursorCol += 1
                return
            }
        }
        var cell = cell
        let merged = appendedGrapheme(cell.char, in: activeCells, column: cursorCol)
        let width = merged.map { $0.newWidth - $0.oldWidth } ?? TerminalCharacterWidth.columns(cell.char)
        if !_isAutoWrapEnabled {
            let glyphWidth = TerminalCharacterWidth.columns(cell.char)
            guard glyphWidth <= cols else { return }
            if width > 0 && cursorCol + width > cols {
                if let merged {
                    cell = activeCells[merged.index]
                    cell.char = merged.character
                    clearGlyph(in: &activeCells, at: merged.index)
                }
                let targetCol = max(0, cols - max(1, TerminalCharacterWidth.columns(cell.char)))
                _ = writeCell(cell, into: &activeCells, column: targetCol)
                cursorCol = max(0, cols - 1)
                return
            }
            cursorCol += writeCell(cell, into: &activeCells, column: cursorCol)
            cursorCol = min(cursorCol, max(0, cols - 1))
            return
        }
        if width > 0 && cursorCol + width > cols && TerminalCharacterWidth.columns(cell.char) <= cols {
            if let merged {
                cell = activeCells[merged.index]
                cell.char = merged.character
                clearGlyph(in: &activeCells, at: merged.index)
            }
            wrapActiveEditingLine()
        }
        cursorCol += writeCell(cell, into: &activeCells, column: cursorCol)
    }

    private func screenNewline() {
        if screenRow == scrollBottom, var grid = screen {
            if scrollTop < grid.count && scrollBottom < grid.count && scrollTop <= scrollBottom {
                grid.remove(at: scrollTop)
                grid.insert([], at: scrollBottom)
                screen = grid
            }
        } else {
            screenRow = min(screenRows - 1, screenRow + 1)
        }
        _screenRevision += 1
    }

    private func screenPut(_ cell: TerminalCell) {
        guard var grid = screen else { return }
        let merged = appendedGrapheme(cell.char, in: grid[screenRow], column: screenColumn)
        var cell = cell
        let width = merged.map { $0.newWidth - $0.oldWidth } ?? TerminalCharacterWidth.columns(cell.char)
        if width > 0 && screenColumn + width > screenColumns {
            if !_isAutoWrapEnabled {
                guard TerminalCharacterWidth.columns(cell.char) <= screenColumns else { return }
                if let merged {
                    cell = grid[screenRow][merged.index]
                    cell.char = merged.character
                    clearGlyph(in: &grid[screenRow], at: merged.index)
                }
                let targetCol = max(0, screenColumns - max(1, TerminalCharacterWidth.columns(cell.char)))
                var row = grid[screenRow]
                _ = writeCell(cell, into: &row, column: targetCol)
                screenColumn = max(0, screenColumns - 1)
                grid[screenRow] = row
                screen = grid
                _screenRevision += 1
                return
            }
            if let merged {
                cell = grid[screenRow][merged.index]
                cell.char = merged.character
                clearGlyph(in: &grid[screenRow], at: merged.index)
                screen = grid
            }
            screenColumn = 0
            screenNewline()
            grid = screen!
        }
        guard TerminalCharacterWidth.columns(cell.char) <= screenColumns else { return }
        var row = grid[screenRow]
        screenColumn += writeCell(cell, into: &row, column: screenColumn)
        if !_isAutoWrapEnabled {
            screenColumn = min(screenColumn, max(0, screenColumns - 1))
        }
        grid[screenRow] = row
        screen = grid
        _screenRevision += 1
    }

    private func handleKittyOrModifyOtherKeysCSI(
        finalChar: Character,
        param: String,
        hasIntermediates: Bool,
        queryResponses: inout [String]
    ) -> Bool {
        guard let command = KittyCSIParser.parse(finalChar: finalChar, param: param, hasIntermediates: hasIntermediates) else {
            return false
        }
        switch command {
        case .push(let flags):
            if screen != nil { alternateKittyKeyboard.push(flags) } else { primaryKittyKeyboard.push(flags) }
        case .pop(let count):
            if screen != nil { alternateKittyKeyboard.pop(count: count) } else { primaryKittyKeyboard.pop(count: count) }
        case .set(let flags, let mode):
            if screen != nil { alternateKittyKeyboard.set(flags, mode: mode) } else { primaryKittyKeyboard.set(flags, mode: mode) }
        case .query:
            let response = screen != nil ? alternateKittyKeyboard.queryResponse() : primaryKittyKeyboard.queryResponse()
            queryResponses.append(response)
        case .setModifyOtherKeys(let mode):
            _modifyOtherKeysMode = mode
        case .queryModifyOtherKeys:
            queryResponses.append("\u{1B}[>4;\(_modifyOtherKeysMode.rawValue)m")
        }
        return true
    }

    private func handleDECPrivateMode(finalChar: Character, param: String) {
        let isSet = (finalChar == "h")
        let isReset = (finalChar == "l")
        guard isSet || isReset else { return }
        let modes = param.dropFirst().split(separator: ";").compactMap { Int($0) }
        for mode in modes {
            switch mode {
            case 1049, 1047, 47:
                if isSet {
                    // Per xterm semantics, re-entering alternate screen while already active is a no-op
                    // (do not wipe an active full-screen TUI frame).
                    guard screen == nil else { continue }
                    savedNormalStyle = currentStyle
                    savedNormalAutoWrap = _isAutoWrapEnabled
                    if mode == 1049 {
                        currentStyle = SGRStyle(foreground: nil, index: nil, bold: false)
                    }
                    screen = Array(repeating: [], count: screenRows)
                    screenRow = 0
                    screenColumn = 0
                    scrollTop = 0
                    scrollBottom = max(0, screenRows - 1)
                    savedScreenPosition = nil
                    _screenRevision += 1
                } else {
                    let wasInAltScreen = (screen != nil)
                    screen = nil
                    scrollTop = 0
                    scrollBottom = max(0, screenRows - 1)
                    _isOriginModeEnabled = false
                    _isCursorHidden = false
                    _isApplicationCursorKeys = false
                    if let savedWrap = savedNormalAutoWrap {
                        _isAutoWrapEnabled = savedWrap
                        savedNormalAutoWrap = nil
                    }
                    if let saved = savedNormalStyle {
                        currentStyle = saved
                        savedNormalStyle = nil
                    } else if wasInAltScreen {
                        currentStyle = SGRStyle(foreground: nil, index: nil, bold: false)
                    }
                    _screenRevision += 1
                    if wasInAltScreen {
                        if normalBufferColumns != screenColumns {
                            _ = reflowNormalBufferLocked(from: normalBufferColumns, to: screenColumns)
                            normalBufferColumns = screenColumns
                        }
                        cursorCol = min(cursorCol, max(0, screenColumns - 1))
                        _isClearPending = true
                    }
                }
            case 1000, 1002, 1003:
                if isSet { _mouseTrackingMode = mode }
                else if _mouseTrackingMode == mode { _mouseTrackingMode = 0 }
            case 1004:
                _isFocusReportingEnabled = isSet
            case 1006:
                _isSGRMouseEnabled = isSet
            case 7:
                _isAutoWrapEnabled = isSet
                if !isSet {
                    let maxCol = max(0, screenColumns - 1)
                    if screen != nil {
                        screenColumn = min(screenColumn, maxCol)
                    } else if isEditingActiveLine {
                        cursorCol = min(cursorCol, maxCol)
                    } else if activeLineCols >= screenColumns {
                        ensureEditingMode()
                        cursorCol = min(cursorCol, maxCol)
                    }
                }
            case 6:
                _isOriginModeEnabled = isSet
                if screen != nil {
                    screenRow = isSet ? scrollTop : 0
                    screenColumn = 0
                    _screenRevision += 1
                } else {
                    ensureEditingMode()
                    cursorCol = 0
                }
            case 1:
                _isApplicationCursorKeys = isSet
            case 2004:
                _isBracketedPasteEnabled = isSet
            case 2026:
                if isSet {
                    if !_isSynchronizedOutputActive {
                        _syncOutputStartedAt = .now
                    }
                    _isSynchronizedOutputActive = true
                } else {
                    _isSynchronizedOutputActive = false
                    _syncOutputStartedAt = nil
                }
            case 25:
                _isCursorHidden = !isSet
                _screenRevision += 1
            default:
                break
            }
        }
    }

    private func handleScreenCSI(finalChar: Character, param: String) {
        guard var grid = screen else { return }
        defer {
            if "JKP@X".contains(finalChar), var updated = screen {
                for row in updated.indices { normalizeWideCells(&updated[row]) }
                screen = updated
            }
        }
        let maxCount = max(screenColumns, screenRows, 65_535)
        let values = param.split(separator: ";", omittingEmptySubsequences: false).map { raw -> Int in
            guard let parsed = Int(raw) else { return 0 }
            return min(max(0, parsed), maxCount)
        }
        let first = values.first ?? 0
        let amount = max(1, first)
        switch finalChar {
        case "m":
            var style = currentStyle
            style.apply(param: param)
            currentStyle = style
        case "H", "f":
            if _isOriginModeEnabled {
                screenRow = min(scrollBottom, max(scrollTop, scrollTop + amount - 1))
            } else {
                screenRow = min(screenRows - 1, max(0, amount - 1))
            }
            screenColumn = min(screenColumns - 1, max(0, (values.count > 1 ? max(1, values[1]) : 1) - 1))
            _screenRevision += 1
        case "A":
            let minRow = _isOriginModeEnabled ? scrollTop : 0
            screenRow = max(minRow, screenRow - amount); _screenRevision += 1
        case "B":
            let maxRow = _isOriginModeEnabled ? scrollBottom : (screenRows - 1)
            screenRow = min(maxRow, screenRow + amount); _screenRevision += 1
        case "C": screenColumn = min(screenColumns - 1, screenColumn + amount); _screenRevision += 1
        case "D": screenColumn = max(0, screenColumn - amount); _screenRevision += 1
        case "E":
            let maxRow = _isOriginModeEnabled ? scrollBottom : (screenRows - 1)
            screenRow = min(maxRow, screenRow + amount); screenColumn = 0; _screenRevision += 1
        case "F":
            let minRow = _isOriginModeEnabled ? scrollTop : 0
            screenRow = max(minRow, screenRow - amount); screenColumn = 0; _screenRevision += 1
        case "G": screenColumn = min(screenColumns - 1, max(0, amount - 1)); _screenRevision += 1
        case "d":
            if _isOriginModeEnabled {
                screenRow = min(scrollBottom, max(scrollTop, scrollTop + amount - 1))
            } else {
                screenRow = min(screenRows - 1, max(0, amount - 1))
            }
            _screenRevision += 1
        case "g":
            if param.isEmpty || (first == 0 && values.count == 1) {
                tabStops.clear(at: min(max(0, screenColumn), max(0, screenColumns - 1)))
                hasCustomTabStops = true
            } else if first == 3 && values.count == 1 {
                tabStops.clearAll()
                hasCustomTabStops = true
            }
        case "I":
            let steps = min(amount, max(1, screenColumns))
            for _ in 0..<steps {
                if let next = tabStops.nextStop(after: screenColumn, limit: screenColumns) {
                    screenColumn = next
                } else {
                    screenColumn = max(0, screenColumns - 1)
                    break
                }
            }
            _screenRevision += 1
        case "Z":
            let steps = min(amount, max(1, screenColumns))
            for _ in 0..<steps {
                if let prev = tabStops.previousStop(before: screenColumn, limit: screenColumns) {
                    screenColumn = prev
                } else {
                    screenColumn = 0
                    break
                }
            }
            _screenRevision += 1
        case "J":
            if first == 2 || first == 3 {
                for row in grid.indices { eraseScreenCells(&grid[row], from: 0, through: screenColumns) }
            } else if first == 0 {
                eraseScreenCells(&grid[screenRow], from: screenColumn, through: screenColumns)
                if screenRow + 1 < screenRows {
                    for row in (screenRow + 1)..<screenRows { eraseScreenCells(&grid[row], from: 0, through: screenColumns) }
                }
            } else if first == 1 {
                if screenRow > 0 {
                    for row in 0..<screenRow { eraseScreenCells(&grid[row], from: 0, through: screenColumns) }
                }
                eraseScreenCells(&grid[screenRow], from: 0, through: min(screenColumns, screenColumn + 1))
            }
            screen = grid; _screenRevision += 1
        case "K":
            if first == 2 { eraseScreenCells(&grid[screenRow], from: 0, through: screenColumns) }
            else if first == 0 { eraseScreenCells(&grid[screenRow], from: screenColumn, through: screenColumns) }
            else if first == 1 { eraseScreenCells(&grid[screenRow], from: 0, through: min(screenColumns, screenColumn + 1)) }
            screen = grid; _screenRevision += 1
        case "r":
            let top = (values.count > 0 && values[0] > 0) ? values[0] : 1
            let bottom = (values.count > 1 && values[1] > 0) ? values[1] : screenRows
            scrollTop = max(0, min(screenRows - 1, top - 1))
            scrollBottom = max(scrollTop, min(screenRows - 1, bottom - 1))
            screenRow = _isOriginModeEnabled ? scrollTop : 0
            screenColumn = 0
            _screenRevision += 1
        case "L":
            if screenRow >= scrollTop && screenRow <= scrollBottom {
                let limit = min(amount, scrollBottom - screenRow + 1)
                for _ in 0..<limit {
                    grid.insert([], at: screenRow)
                    if scrollBottom + 1 < grid.count {
                        grid.remove(at: scrollBottom + 1)
                    } else if !grid.isEmpty {
                        grid.removeLast()
                    }
                }
                screen = grid; _screenRevision += 1
            }
        case "M":
            if screenRow >= scrollTop && screenRow <= scrollBottom {
                let limit = min(amount, scrollBottom - screenRow + 1)
                for _ in 0..<limit {
                    grid.remove(at: screenRow)
                    grid.insert([], at: scrollBottom)
                }
                screen = grid; _screenRevision += 1
            }
        case "S":
            let limit = min(amount, scrollBottom - scrollTop + 1)
            for _ in 0..<limit {
                if scrollTop < grid.count {
                    grid.remove(at: scrollTop)
                    grid.insert([], at: scrollBottom)
                }
            }
            screen = grid; _screenRevision += 1
        case "T":
            let limit = min(amount, scrollBottom - scrollTop + 1)
            for _ in 0..<limit {
                if scrollBottom < grid.count {
                    grid.remove(at: scrollBottom)
                    grid.insert([], at: scrollTop)
                }
            }
            screen = grid; _screenRevision += 1
        case "P":
            if screenRow < grid.count {
                var row = grid[screenRow]
                if screenColumn < row.count {
                    let toRemove = min(amount, row.count - screenColumn)
                    row.removeSubrange(screenColumn..<(screenColumn + toRemove))
                    grid[screenRow] = row
                    screen = grid; _screenRevision += 1
                }
            }
        case "@":
            if screenRow < grid.count {
                var row = grid[screenRow]
                if screenColumn > row.count {
                    row.append(contentsOf: repeatElement(TerminalCell(char: " "), count: screenColumn - row.count))
                }
                let blanks = Array(repeating: styledEraseCell(), count: min(amount, screenColumns))
                row.insert(contentsOf: blanks, at: min(screenColumn, row.count))
                if row.count > screenColumns {
                    row = Array(row.prefix(screenColumns))
                }
                grid[screenRow] = row
                screen = grid; _screenRevision += 1
            }
        case "X":
            if screenRow < grid.count {
                var row = grid[screenRow]
                let end = min(screenColumn + amount, screenColumns)
                if screenColumn > row.count {
                    row.append(contentsOf: repeatElement(TerminalCell(char: " "), count: screenColumn - row.count))
                }
                while row.count < end {
                    row.append(TerminalCell(char: " "))
                }
                for c in screenColumn..<min(end, row.count) {
                    clearGlyph(in: &row, at: c)
                    row[c] = styledEraseCell()
                }
                grid[screenRow] = row
                screen = grid; _screenRevision += 1
            }
        case "s":
            savedScreenPosition = (screenRow, screenColumn)
        case "u":
            if let saved = savedScreenPosition {
                screenRow = min(screenRows - 1, max(0, saved.0))
                screenColumn = min(screenColumns - 1, max(0, saved.1))
                _screenRevision += 1
            }
        default: break
        }
    }
    
    private func handleCSI(finalChar: Character, param: String) {
        defer {
            if "JKP@X".contains(finalChar) { normalizeWideCells(&activeCells) }
        }
        switch finalChar {
        case "h":
            if param == "?2004" {
                _isBracketedPasteEnabled = true
            }
        case "l":
            if param == "?2004" {
                _isBracketedPasteEnabled = false
            }
        case "m": // SGR Color & Style
            var style = currentStyle
            style.apply(param: param)
            currentStyle = style
        case "J": // Erase in Display (with Back-Color Erase support)
            let mode = Int(param) ?? 0
            _normalContentRevision += 1
            if mode == 0 {
                ensureEditingMode()
                if hasBackgroundEraseColor {
                    let end = max(cursorCol, screenColumns)
                    while activeCells.count < end { activeCells.append(TerminalCell(char: " ")) }
                    for k in cursorCol..<end {
                        clearGlyph(in: &activeCells, at: k)
                        activeCells[k] = styledEraseCell()
                    }
                    for rowIndex in belowActiveRows.indices {
                        belowActiveRows[rowIndex] = Array(repeating: styledEraseCell(), count: screenColumns)
                    }
                } else {
                    if cursorCol < activeCells.count {
                        activeCells.removeSubrange(cursorCol..<activeCells.count)
                    }
                    belowActiveRows.removeAll(keepingCapacity: true)
                    belowActiveSoftWrapped.removeAll(keepingCapacity: true)
                    activeLineSoftWrapped = false
                }
            } else if mode == 1 {
                ensureEditingMode()
                let limit = hasBackgroundEraseColor ? min(screenColumns, cursorCol + 1) : min(cursorCol + 1, activeCells.count)
                while activeCells.count < limit { activeCells.append(TerminalCell(char: " ")) }
                for k in 0..<limit {
                    clearGlyph(in: &activeCells, at: k)
                    activeCells[k] = styledEraseCell()
                }
            } else if mode == 2 || mode == 3 {
                clearOccupiedSlotsLocked()
                head = 0
                count = 0
                _totalCommittedCount = 0
                _normalClearEpoch += 1
                _minRewoundCommittedCount = nil
                activeLine = ""
                activeLineCols = 0
                activeLineSoftWrapped = false
                activeCells.removeAll(keepingCapacity: true)
                belowActiveRows.removeAll(keepingCapacity: true)
                belowActiveSoftWrapped.removeAll(keepingCapacity: true)
                isEditingActiveLine = false
                cursorCol = 0
                shellIntegration.reset()
                _isClearPending = true
            }
        case "K": // Erase in Line (with Back-Color Erase support)
            _normalContentRevision += 1
            if param.isEmpty || param == "0" {
                // Erase from cursor to end of line
                if hasBackgroundEraseColor {
                    let end = max(cursorCol, screenColumns)
                    while activeCells.count < end { activeCells.append(TerminalCell(char: " ")) }
                    for k in cursorCol..<end {
                        clearGlyph(in: &activeCells, at: k)
                        activeCells[k] = styledEraseCell()
                    }
                } else if cursorCol < activeCells.count {
                    activeCells.removeSubrange(cursorCol..<activeCells.count)
                }
            } else if param == "1" {
                // Erase from start of line to cursor
                let limit = hasBackgroundEraseColor ? min(screenColumns, cursorCol + 1) : min(cursorCol + 1, activeCells.count)
                while activeCells.count < limit { activeCells.append(TerminalCell(char: " ")) }
                for k in 0..<limit {
                    clearGlyph(in: &activeCells, at: k)
                    activeCells[k] = styledEraseCell()
                }
            } else if param == "2" {
                // Erase entire line
                if hasBackgroundEraseColor {
                    activeCells = Array(repeating: styledEraseCell(), count: screenColumns)
                } else {
                    activeCells.removeAll(keepingCapacity: true)
                }
            }
        case "C": // Cursor Forward (Right)
            let n = min(max(1, Int(param) ?? 1), max(screenColumns, 65_535))
            cursorCol = min(max(0, screenColumns - 1), cursorCol + n)
        case "D": // Cursor Backward (Left)
            let n = min(max(1, Int(param) ?? 1), max(screenColumns, 65_535))
            cursorCol = max(0, cursorCol - n)
        case "A": // Cursor Up
            moveNormalCursorUp(min(max(1, Int(param) ?? 1), max(screenRows, historyLimit)))
        case "B": // Cursor Down
            moveNormalCursorDown(min(max(1, Int(param) ?? 1), max(screenRows, historyLimit)))
        case "E": // Cursor Next Line
            moveNormalCursorDown(min(max(1, Int(param) ?? 1), max(screenRows, historyLimit)))
            cursorCol = 0
        case "F": // Cursor Previous Line
            moveNormalCursorUp(min(max(1, Int(param) ?? 1), max(screenRows, historyLimit)))
            cursorCol = 0
        case "G": // Cursor Horizontal Absolute
            let col = min(max(1, Int(param) ?? 1), max(screenColumns, 65_535))
            cursorCol = min(max(0, screenColumns - 1), max(0, col - 1))
        case "H", "f": // Cursor Position
            if param.contains(";") {
                let parts = param.split(separator: ";", omittingEmptySubsequences: false)
                if parts.count >= 2, let col = Int(parts[1]) {
                    cursorCol = min(max(0, screenColumns - 1), max(0, col - 1))
                }
            } else {
                cursorCol = 0
            }
        case "g": // Tabulation Clear (TBC)
            if param.isEmpty || param == "0" {
                tabStops.clear(at: min(max(0, cursorCol), max(0, screenColumns - 1)))
                hasCustomTabStops = true
            } else if param == "3" {
                tabStops.clearAll()
                hasCustomTabStops = true
            }
        case "I": // Cursor Horizontal Forward Tabulation (CHT)
            let steps = min(max(1, Int(param) ?? 1), max(1, screenColumns))
            for _ in 0..<steps {
                if let next = tabStops.nextStop(after: cursorCol, limit: screenColumns) {
                    cursorCol = next
                } else {
                    cursorCol = max(0, screenColumns - 1)
                    break
                }
            }
        case "Z": // Cursor Backward Tabulation (CBT)
            let steps = min(max(1, Int(param) ?? 1), max(1, screenColumns))
            for _ in 0..<steps {
                if let prev = tabStops.previousStop(before: cursorCol, limit: screenColumns) {
                    cursorCol = prev
                } else {
                    cursorCol = 0
                    break
                }
            }
        case "@": // Insert Character (ICH)
            _normalContentRevision += 1
            let n = min(max(1, Int(param) ?? 1), screenColumns)
            let safeCursor = min(max(0, cursorCol), screenColumns)
            if safeCursor > activeCells.count {
                let pad = safeCursor - activeCells.count
                activeCells.append(contentsOf: repeatElement(TerminalCell(char: " ", fgHex: nil, isBold: false), count: pad))
            }
            let blanks = Array(repeating: styledEraseCell(), count: n)
            activeCells.insert(contentsOf: blanks, at: min(safeCursor, activeCells.count))
            if activeCells.count > screenColumns {
                activeCells = Array(activeCells.prefix(screenColumns))
            }
        case "P": // Delete Character (DCH)
            _normalContentRevision += 1
            let n = min(max(1, Int(param) ?? 1), max(screenColumns, activeCells.count))
            if cursorCol < activeCells.count {
                let toRemove = min(n, activeCells.count - cursorCol)
                activeCells.removeSubrange(cursorCol..<(cursorCol + toRemove))
            }
        case "X": // Erase Character (ECH, with Back-Color Erase support)
            _normalContentRevision += 1
            let n = min(max(1, Int(param) ?? 1), screenColumns)
            if hasBackgroundEraseColor {
                let end = min(screenColumns, cursorCol + n)
                if cursorCol < end {
                    while activeCells.count < end { activeCells.append(TerminalCell(char: " ")) }
                    for k in cursorCol..<end {
                        clearGlyph(in: &activeCells, at: k)
                        activeCells[k] = styledEraseCell()
                    }
                }
            } else if cursorCol < activeCells.count {
                let toErase = min(n, activeCells.count - cursorCol)
                for k in cursorCol..<(cursorCol + toErase) {
                    clearGlyph(in: &activeCells, at: k)
                    activeCells[k] = styledEraseCell()
                }
            }
        default:
            break
        }
    }
    
    private func commitActiveLine(softWrapped: Bool = false) {
        if isEditingActiveLine {
            let line = renderCellsToString(activeCells, trimAfterColumn: cursorCol)
            let resolvedSoft = (!softWrapped && !belowActiveRows.isEmpty) ? activeLineSoftWrapped : softWrapped
            commitFastLine(line, softWrapped: resolvedSoft)
            if !belowActiveRows.isEmpty {
                activeCells = belowActiveRows.removeFirst()
                activeLineSoftWrapped = belowActiveSoftWrapped.isEmpty ? false : belowActiveSoftWrapped.removeFirst()
                cursorCol = 0
            } else {
                activeCells.removeAll(keepingCapacity: true)
                activeLineSoftWrapped = false
                isEditingActiveLine = false
                cursorCol = 0
            }
        } else {
            commitFastLine(activeLine, softWrapped: softWrapped)
            activeLine = ""
            activeLineCols = 0
            activeLineSoftWrapped = false
        }
    }
    
    private func commitFastLine(_ line: String, softWrapped: Bool = false) {
        let index = (head + count) % historyLimit
        if count < historyLimit {
            buffer[index] = line
            softWrappedFlags[index] = softWrapped
            count += 1
        } else {
            buffer[head] = line
            softWrappedFlags[head] = softWrapped
            head = (head + 1) % historyLimit
        }
        _totalCommittedCount += 1
        _normalContentRevision += 1
        if hasActionTriggers {
            pendingTriggerRawLines.append(line)
            lastEvaluatedActiveTriggerLine = ""
        }
    }
    
    private func renderCellsToString(_ cells: [TerminalCell], trimAfterColumn: Int = 0) -> String {
        // Trim trailing erasure spaces at or past cursorCol (e.g. from \b \b or erase operations)
        var effectiveCount = cells.count
        while effectiveCount > trimAfterColumn && cells[effectiveCount - 1].char == " " && !cells[effectiveCount - 1].isContinuation && cells[effectiveCount - 1].style.background == nil && cells[effectiveCount - 1].style.backgroundIndex == nil && !cells[effectiveCount - 1].style.inverse {
            effectiveCount -= 1
        }
        guard effectiveCount > 0 else { return "" }
        var result = ""
        result.reserveCapacity(effectiveCount + 16)
        let defaultStyle = SGRStyle(foreground: nil, index: nil, bold: false)
        var previousStyle = defaultStyle
        for cell in cells.prefix(effectiveCount) where !cell.isContinuation {
            let style = cell.style
            if !style.visualEquals(previousStyle) {
                result.append(style.escapeSequence)
            }
            if style.linkURI != previousStyle.linkURI {
                if let uri = style.linkURI {
                    result.append("\u{1B}]8;;\(uri)\u{1B}\\")
                } else {
                    result.append("\u{1B}]8;;\u{1B}\\")
                }
            }
            previousStyle = style
            result.append(cell.char)
        }
        if previousStyle.hasVisualAttributes { result.append("\u{1B}[0m") }
        if previousStyle.linkURI != nil { result.append("\u{1B}]8;;\u{1B}\\") }
        return result
    }
    
    private func deliverTriggers(for rawLines: [String], allowAutoResponse: Bool) {
        guard !rawLines.isEmpty else { return }
        let notificationHandler = onDesktopNotification
        let responseHandler = onTriggerSendResponse
        guard notificationHandler != nil || responseHandler != nil else { return }

        var notifications: [OSCDesktopNotification] = []
        var responses: [String] = []
        for rawLine in rawLines {
            let plain = rawLine.contains("\u{1B}") ? vtParser.parseANSI(rawLine).map(\.text).joined() : rawLine
            guard !plain.isEmpty else { continue }
            for event in triggerEvaluator.evaluateActions(in: plain, allowAutoResponse: allowAutoResponse) {
                switch event.trigger.action {
                case .notify(let title):
                    let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
                    notifications.append(OSCDesktopNotification(title: cleanTitle.isEmpty ? nil : cleanTitle, body: plain))
                case .sendResponse(let responseText):
                    if !responseText.isEmpty {
                        responses.append(responseText)
                    }
                case .highlight:
                    break
                }
            }
        }
        if let notificationHandler {
            for item in notifications {
                notificationHandler(item.title, item.body)
            }
        }
        if let responseHandler {
            for response in responses {
                responseHandler(response)
            }
        }
    }

    /// Append a single line into circular buffer
    public func appendLine(_ line: String) {
        lock.lock()
        commitFastLine(line)
        let updateHandler = _onUpdate
        if !hasActionTriggers {
            lock.unlock()
            updateHandler?()
            return
        }
        let linesToCheck = pendingTriggerRawLines
        pendingTriggerRawLines.removeAll(keepingCapacity: true)
        let autoResponseGate = _isTriggerAutoResponseEnabled
        let hasResponseHandler = (_onTriggerSendResponse != nil)
        lock.unlock()

        if !linesToCheck.isEmpty {
            let allowAutoResponse = autoResponseGate?() ?? hasResponseHandler
            deliverTriggers(for: linesToCheck, allowAutoResponse: allowAutoResponse)
        }
        updateHandler?()
    }
    
    /// Append multiple lines
    public func appendLines(_ lines: [String]) {
        lock.lock()
        for line in lines {
            let index = (head + count) % historyLimit
            if count < historyLimit {
                buffer[index] = line
                softWrappedFlags[index] = false
                count += 1
            } else {
                buffer[head] = line
                softWrappedFlags[head] = false
                head = (head + 1) % historyLimit
            }
            if hasActionTriggers {
                pendingTriggerRawLines.append(line)
            }
        }
        _totalCommittedCount += Int64(lines.count)
        if !lines.isEmpty {
            _normalContentRevision += 1
            lastEvaluatedActiveTriggerLine = ""
        }
        let updateHandler = _onUpdate
        if !hasActionTriggers {
            lock.unlock()
            updateHandler?()
            return
        }
        let linesToCheck = pendingTriggerRawLines
        pendingTriggerRawLines.removeAll(keepingCapacity: true)
        let autoResponseGate = _isTriggerAutoResponseEnabled
        let hasResponseHandler = (_onTriggerSendResponse != nil)
        lock.unlock()

        if !linesToCheck.isEmpty {
            let allowAutoResponse = autoResponseGate?() ?? hasResponseHandler
            deliverTriggers(for: linesToCheck, allowAutoResponse: allowAutoResponse)
        }
        updateHandler?()
    }
    
    /// Return all active lines in chronological order
    public func allLines() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        
        let trailing = activeRenderedLines()
        var result = [String]()
        result.reserveCapacity(count + trailing.count)
        for i in 0..<count {
            let index = (head + i) % historyLimit
            result.append(buffer[index])
        }
        result.append(contentsOf: trailing)
        return result
    }
    
    /// Return lines from offset to count for incremental rendering
    public func lines(from start: Int, count requestedCount: Int) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        
        guard start >= 0, start < count, requestedCount > 0 else { return [] }
        let available = count - start
        let fetchCount = min(requestedCount, available)
        var result = [String]()
        result.reserveCapacity(fetchCount)
        for i in 0..<fetchCount {
            let index = (head + start + i) % historyLimit
            result.append(buffer[index])
        }
        return result
    }
    
    /// Get the total number of lines in the buffer
    public var lineCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return count + activeRenderedLines().count
    }
    
    /// Returns the number of backing array slots currently holding non-empty strings (for memory reclamation verification).
    public var nonEmptyBackingSlotCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return buffer.reduce(0) { $0 + ($1.isEmpty ? 0 : 1) }
    }

    private func clearOccupiedSlotsLocked() {
        for i in 0..<count {
            let idx = (head + i) % historyLimit
            buffer[idx] = ""
            softWrappedFlags[idx] = false
        }
    }

    private func softResetTerminalState() {
        _isFocusReportingEnabled = false
        _isAutoWrapEnabled = true
        _isOriginModeEnabled = false
        _isCursorHidden = false
        _isApplicationCursorKeys = false
        currentStyle = SGRStyle(foreground: nil, index: nil, bold: false)
        savedScreenPosition = nil
        scrollTop = 0
        scrollBottom = max(0, screenRows - 1)
        _screenRevision += 1
    }

    private func resetTerminalState() {
        clearOccupiedSlotsLocked()
        head = 0; count = 0; _totalCommittedCount = 0; _minRewoundCommittedCount = nil
        activeLine = ""; activeLineCols = 0; activeLineSoftWrapped = false
        activeCells.removeAll(keepingCapacity: false)
        belowActiveRows.removeAll(keepingCapacity: false)
        belowActiveSoftWrapped.removeAll(keepingCapacity: false)
        isEditingActiveLine = false; cursorCol = 0
        currentStyle = SGRStyle(foreground: nil, index: nil, bold: false)
        savedNormalStyle = nil
        pendingSequence = ""; screen = nil
        screenRow = 0; screenColumn = 0
        scrollTop = 0; scrollBottom = screenRows - 1
        savedScreenPosition = nil
        _isCursorHidden = false; _isApplicationCursorKeys = false
        _isBracketedPasteEnabled = false; _mouseTrackingMode = 0; _isSGRMouseEnabled = false
        _isFocusReportingEnabled = false
        _isAutoWrapEnabled = true
        _isOriginModeEnabled = false
        tabStops.resetToEvery8(columns: screenColumns)
        hasCustomTabStops = false
        _windowTitle = nil
        primaryKittyKeyboard.reset()
        alternateKittyKeyboard.reset()
        _modifyOtherKeysMode = .disabled
        _isBellPending = false
        _isSynchronizedOutputActive = false
        _syncOutputStartedAt = nil
        shellIntegration.reset()
        pendingTriggerRawLines.removeAll(keepingCapacity: false)
        lastEvaluatedActiveTriggerLine = ""
        _normalContentRevision += 1
        _normalClearEpoch += 1
        _screenRevision += 1; _isClearPending = true
    }

    /// Clear all lines and immediately release backing scrollback string memory
    public func clear() {
        lock.lock()
        clearOccupiedSlotsLocked()
        head = 0
        count = 0
        _totalCommittedCount = 0
        _normalContentRevision += 1
        _normalClearEpoch += 1
        _minRewoundCommittedCount = nil
        activeLine = ""
        activeLineCols = 0
        activeLineSoftWrapped = false
        activeCells.removeAll(keepingCapacity: false)
        belowActiveRows.removeAll(keepingCapacity: false)
        belowActiveSoftWrapped.removeAll(keepingCapacity: false)
        isEditingActiveLine = false
        cursorCol = 0
        pendingSequence = ""
        currentStyle = SGRStyle(foreground: nil, index: nil, bold: false)
        savedNormalStyle = nil
        _isBellPending = false
        _isClearPending = true
        _isSynchronizedOutputActive = false
        _syncOutputStartedAt = nil
        pendingTriggerRawLines.removeAll(keepingCapacity: false)
        lastEvaluatedActiveTriggerLine = ""
        shellIntegration.reset()
        let updateHandler = _onUpdate
        lock.unlock()
        
        updateHandler?()
    }

    /// Returns whether the line at 0-based buffer index `index` wrapped softly due to reaching terminal width.
    public func isLineSoftWrapped(at index: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard index >= 0 && index < count else { return false }
        return softWrappedFlags[(head + index) % historyLimit]
    }

    /// Returns whether the line at monotonic lifetime index `lifetimeIndex` wrapped softly.
    public func isLifetimeLineSoftWrapped(at lifetimeIndex: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let total = Int(_totalCommittedCount)
        let oldest = total - count
        guard lifetimeIndex >= oldest && lifetimeIndex < total else { return false }
        return softWrappedFlags[(head + (lifetimeIndex - oldest)) % historyLimit]
    }

    /// Extracts plain-text selection across logical lines, stripping pseudo-newlines on soft-wrapped boundaries.
    public func extractSelectionText(startLine: Int, startColumn: Int, endLine: Int, endColumn: Int) -> String {
        lock.lock()
        let trailing = activeRenderedLines()
        var linesSnapshot: [String] = []
        var softFlags: [Bool] = []
        linesSnapshot.reserveCapacity(count + trailing.count)
        softFlags.reserveCapacity(count + trailing.count)
        for i in 0..<count {
            let idx = (head + i) % historyLimit
            linesSnapshot.append(buffer[idx])
            softFlags.append(softWrappedFlags[idx])
        }
        for (idx, line) in trailing.enumerated() {
            linesSnapshot.append(line)
            if idx == 0 && trailing.count > 1 {
                softFlags.append(activeLineSoftWrapped)
            } else if idx > 0 && idx - 1 < belowActiveSoftWrapped.count {
                softFlags.append(belowActiveSoftWrapped[idx - 1])
            } else {
                softFlags.append(false)
            }
        }
        lock.unlock()

        guard !linesSnapshot.isEmpty else { return "" }
        var sLine = max(0, min(linesSnapshot.count - 1, startLine))
        var eLine = max(0, min(linesSnapshot.count - 1, endLine))
        var sCol = max(0, startColumn)
        var eCol = max(0, endColumn)
        if sLine > eLine || (sLine == eLine && sCol > eCol) {
            swap(&sLine, &eLine)
            swap(&sCol, &eCol)
        }

        func plainText(for raw: String) -> String {
            raw.contains("\u{1B}") ? vtParser.parseANSI(raw).map(\.text).joined() : raw
        }

        if sLine == eLine {
            let plain = plainText(for: linesSnapshot[sLine])
            let clampedStart = min(sCol, plain.count)
            let clampedEnd = max(clampedStart, min(eCol, plain.count))
            let startIdx = plain.index(plain.startIndex, offsetBy: clampedStart)
            let endIdx = plain.index(plain.startIndex, offsetBy: clampedEnd)
            return String(plain[startIdx..<endIdx])
        }

        var result = ""
        for idx in sLine...eLine {
            let plain = plainText(for: linesSnapshot[idx])
            if idx == sLine {
                let startOffset = min(sCol, plain.count)
                let startIndex = plain.index(plain.startIndex, offsetBy: startOffset)
                result.append(contentsOf: plain[startIndex...])
            } else if idx == eLine {
                let endOffset = min(eCol, plain.count)
                let endIndex = plain.index(plain.startIndex, offsetBy: endOffset)
                result.append(contentsOf: plain[..<endIndex])
            } else {
                result.append(contentsOf: plain)
            }
            if idx < eLine && !softFlags[idx] {
                result.append("\n")
            }
        }
        return result
    }

    /// Extracts text from rendered `NSTextStorage` backing string, stripping soft-wrap pseudo-newlines.
    public func extractLosslessSelection(
        fromRenderedText text: NSString,
        selectedRange: NSRange,
        renderedCommittedLineLengths: ArraySlice<Int>,
        oldestRenderedLifetimeIndex: Int
    ) -> String {
        guard selectedRange.location != NSNotFound,
              selectedRange.length > 0,
              NSMaxRange(selectedRange) <= text.length else {
            return ""
        }
        lock.lock()
        let totalCommitted = Int(_totalCommittedCount)
        let retainedCount = count
        let oldestBuffered = totalCommitted - retainedCount
        let selStart = selectedRange.location
        let selEnd = NSMaxRange(selectedRange)

        var result = ""
        var cursor = selStart
        var lineStart = 0

        for (offset, lineLen) in renderedCommittedLineLengths.enumerated() {
            let lineEnd = lineStart + lineLen
            if lineEnd <= selStart {
                lineStart = lineEnd
                continue
            }
            if lineStart >= selEnd {
                break
            }
            let lifetimeIndex = oldestRenderedLifetimeIndex + offset
            let isSoft: Bool
            if lifetimeIndex >= oldestBuffered && lifetimeIndex < totalCommitted {
                isSoft = softWrappedFlags[(head + (lifetimeIndex - oldestBuffered)) % historyLimit]
            } else {
                isSoft = false
            }
            if isSoft, lineLen > 0, lineEnd <= text.length, text.character(at: lineEnd - 1) == 0x0A {
                let newlinePos = lineEnd - 1
                if newlinePos >= cursor && newlinePos < selEnd {
                    if newlinePos > cursor {
                        result.append(text.substring(with: NSRange(location: cursor, length: newlinePos - cursor)))
                    }
                    cursor = newlinePos + 1
                }
            }
            lineStart = lineEnd
        }
        lock.unlock()

        if cursor < selEnd {
            result.append(text.substring(with: NSRange(location: cursor, length: selEnd - cursor)))
        }
        return result
    }

    // MARK: - Logical Line Reflow

    private func reflowNormalBufferLocked(from oldCols: Int, to newCols: Int) -> Bool {
        let hasActiveTrailing = isEditingActiveLine || !activeLine.isEmpty
        guard count > 0 || hasActiveTrailing else { return false }

        let oldCount = count
        let oldestLifetime = Int(_totalCommittedCount) - oldCount
        var newLines: [String] = []
        var newFlags: [Bool] = []
        newLines.reserveCapacity(oldCount)
        newFlags.reserveCapacity(oldCount)
        var oldToNewStart = [Int](repeating: 0, count: oldCount + 1)

        var k = 0
        var joinedCommittedRange: ClosedRange<Int>? = nil

        while k < oldCount {
            let runStart = k
            while k < oldCount - 1 && softWrappedFlags[(head + k) % historyLimit] {
                k += 1
            }
            let runEnd = k
            let lastIsSoft = softWrappedFlags[(head + runEnd) % historyLimit]
            if runEnd == oldCount - 1 && lastIsSoft && hasActiveTrailing {
                joinedCommittedRange = runStart...runEnd
                break
            }
            let (wrapped, chunkOffsets) = reflowPhysicalLinesLocked(startOffset: runStart, endOffset: runEnd, newCols: newCols)
            let baseNew = newLines.count
            for idx in runStart...runEnd {
                let localIdx = idx - runStart
                let sub = localIdx < chunkOffsets.count ? chunkOffsets[localIdx] : 0
                oldToNewStart[idx] = oldestLifetime + baseNew + sub
            }
            for item in wrapped {
                newLines.append(item.text)
                newFlags.append(item.softWrapped)
            }
            k = runEnd + 1
        }

        let baseNewBeforeActive = newLines.count
        if let joinedRange = joinedCommittedRange {
            reflowTrailingActiveLocked(
                joinedCommittedRange: joinedRange,
                oldestLifetime: oldestLifetime,
                newCols: newCols,
                newLines: &newLines,
                newFlags: &newFlags,
                oldToNewStart: &oldToNewStart
            )
            oldToNewStart[oldCount] = oldestLifetime + newLines.count
        } else if hasActiveTrailing {
            reflowTrailingActiveLocked(
                joinedCommittedRange: nil,
                oldestLifetime: oldestLifetime,
                newCols: newCols,
                newLines: &newLines,
                newFlags: &newFlags,
                oldToNewStart: &oldToNewStart
            )
            oldToNewStart[oldCount] = oldestLifetime + baseNewBeforeActive
        } else {
            oldToNewStart[oldCount] = oldestLifetime + newLines.count
        }

        let retainedCount = min(newLines.count, historyLimit)
        let dropCount = newLines.count - retainedCount
        // Clear only previously occupied slots (O(oldCount)) and overwrite in-place
        // instead of allocating full `historyLimit`-sized arrays on every resize.
        for i in 0..<oldCount {
            let idx = (head + i) % historyLimit
            buffer[idx] = ""
            softWrappedFlags[idx] = false
        }
        for i in 0..<retainedCount {
            buffer[i] = newLines[dropCount + i]
            softWrappedFlags[i] = newFlags[dropCount + i]
        }
        head = 0
        count = retainedCount
        _totalCommittedCount = Int64(oldestLifetime + newLines.count)
        _normalContentRevision += 1
        _normalClearEpoch += 1
        _minRewoundCommittedCount = nil
        _isClearPending = true

        let oldTotal = oldestLifetime + oldCount
        let newTotal = Int(_totalCommittedCount)
        shellIntegration.remapLines { oldLine in
            if oldLine < oldestLifetime {
                return oldLine
            }
            if oldLine > oldTotal {
                return newTotal + (oldLine - oldTotal)
            }
            return oldToNewStart[oldLine - oldestLifetime]
        }
        return true
    }

    private func isPlainASCII(_ string: String) -> Bool {
        string.utf8.allSatisfy { $0 >= 32 && $0 < 127 }
    }

    private func wrapCellsLocked(_ cells: [TerminalCell], newCols: Int) -> (chunks: [[TerminalCell]], chunkStartCellOffsets: [Int]) {
        guard !cells.isEmpty else {
            return ([[]], [0])
        }
        var chunks: [[TerminalCell]] = []
        var chunkStarts: [Int] = [0]
        var current: [TerminalCell] = []
        var currentWidth = 0
        var idx = 0
        while idx < cells.count {
            let cell = cells[idx]
            if cell.isContinuation {
                idx += 1
                continue
            }
            let hasCont = (idx + 1 < cells.count && cells[idx + 1].isContinuation)
            let width = hasCont ? 2 : max(1, TerminalCharacterWidth.columns(cell.char))
            if currentWidth > 0 && currentWidth + width > newCols {
                chunks.append(current)
                current.removeAll(keepingCapacity: true)
                currentWidth = 0
                chunkStarts.append(idx)
            }
            current.append(cell)
            if hasCont {
                current.append(cells[idx + 1])
                idx += 2
            } else {
                idx += 1
            }
            currentWidth += width
        }
        chunks.append(current)
        return (chunks, chunkStarts)
    }

    /// Fast visible display-width check for a single non-soft-wrapped ANSI/Unicode line.
    /// Returns the display column width when `<= maxWidth`, or `nil` if the line exceeds `maxWidth`
    /// or contains unexpected control characters requiring full cell parsing.
    private func fastSingleLineVisibleWidth(_ line: String, maxWidth: Int) -> Int? {
        func scan(_ buf: UnsafeBufferPointer<UInt8>) -> Int? {
            let len = buf.count
            var i = 0
            var width = 0
            while i < len {
                let b = buf[i]
                if b >= 0x20 && b < 0x7F {
                    width += 1
                    if width > maxWidth { return nil }
                    i += 1
                } else if b == 0x1B {
                    let next = i + 1
                    guard next < len else { return nil }
                    let nb = buf[next]
                    if nb == 0x5B { // CSI
                        var j = next + 1
                        var hasIntermediates = false
                        var foundFinal = false
                        while j < len {
                            let c = buf[j]
                            if c >= 0x30 && c <= 0x3F {
                                if hasIntermediates { return nil }
                                j += 1
                            } else if c >= 0x20 && c <= 0x2F {
                                hasIntermediates = true
                                j += 1
                            } else if c >= 0x40 && c <= 0x7E {
                                foundFinal = true
                                break
                            } else {
                                return nil
                            }
                        }
                        guard foundFinal else { return nil }
                        i = j + 1
                    } else if nb == 0x5D { // OSC
                        var j = next + 1
                        while j < len && buf[j] != 0x07 && buf[j] != 0x1B {
                            j += 1
                        }
                        guard j < len else { return nil }
                        if buf[j] == 0x07 {
                            i = j + 1
                        } else if j + 1 < len && buf[j + 1] == 0x5C {
                            i = j + 2
                        } else {
                            return nil
                        }
                    } else if nb == 0x50 || nb == 0x5E || nb == 0x5F || nb == 0x58 { // DCS/PM/APC/SOS
                        var k = next + 1
                        var foundST = false
                        while k + 1 < len {
                            if buf[k] == 0x1B && buf[k + 1] == 0x5C {
                                i = k + 2
                                foundST = true
                                break
                            }
                            k += 1
                        }
                        guard foundST else { return nil }
                    } else if nb == 0x28 || nb == 0x29 || nb == 0x2A || nb == 0x2B ||
                              nb == 0x2D || nb == 0x2E || nb == 0x2F || nb == 0x25 ||
                              nb == 0x23 || nb == 0x20 {
                        let designator = next + 1
                        guard designator < len else { return nil }
                        i = designator + 1
                    } else {
                        i = next + 1
                    }
                } else if b >= 0x80 {
                    // Non-ASCII UTF-8 span: collect contiguous non-ASCII bytes and measure grapheme columns.
                    // Note: include any immediately preceding ASCII base? No, combining marks after ASCII
                    // could attach to the previous ASCII char; bail to general cell path if previous char was ASCII
                    // and this starts a zero-width combining sequence, otherwise decode slice cleanly.
                    let runStart = i
                    while i < len && buf[i] >= 0x80 {
                        i += 1
                    }
                    let slice = String(decoding: UnsafeBufferPointer(rebasing: buf[runStart..<i]), as: UTF8.self)
                    let cols = TerminalCharacterWidth.columns(of: slice)
                    width += cols
                    if width > maxWidth { return nil }
                } else {
                    // Raw control character (< 0x20 other than ESC, or 0x7F)
                    return nil
                }
            }
            return width
        }

        if let result = line.utf8.withContiguousStorageIfAvailable({ scan($0) }) {
            return result
        }
        var copy = line
        copy.makeContiguousUTF8()
        return copy.utf8.withContiguousStorageIfAvailable { scan($0) } ?? nil
    }

    private func reflowPhysicalLinesLocked(startOffset: Int, endOffset: Int, newCols: Int) -> (lines: [(text: String, softWrapped: Bool)], oldSubOffsets: [Int]) {
        if startOffset == endOffset {
            let single = buffer[(head + startOffset) % historyLimit]
            if single.isEmpty {
                return ([("", false)], [0])
            }
            if isPlainASCII(single) {
                if single.utf8.count <= newCols {
                    return ([(single, false)], [0])
                }
            } else if let visibleCols = fastSingleLineVisibleWidth(single, maxWidth: newCols),
                      visibleCols <= newCols {
                return ([(single, false)], [0])
            }
        }

        var allASCII = true
        for offset in startOffset...endOffset {
            let line = buffer[(head + offset) % historyLimit]
            if !isPlainASCII(line) {
                allASCII = false
                break
            }
        }

        if allASCII {
            var combined = ""
            var startBytes: [Int] = []
            startBytes.reserveCapacity(endOffset - startOffset + 1)
            for offset in startOffset...endOffset {
                startBytes.append(combined.utf8.count)
                combined.append(buffer[(head + offset) % historyLimit])
            }
            if combined.isEmpty {
                return ([("", false)], startBytes.map { _ in 0 })
            }
            let utf8 = combined.utf8
            var result: [(String, Bool)] = []
            var cursor = utf8.startIndex
            while cursor < utf8.endIndex {
                let end = utf8.index(cursor, offsetBy: newCols, limitedBy: utf8.endIndex) ?? utf8.endIndex
                let slice = String(decoding: utf8[cursor..<end], as: UTF8.self)
                result.append((slice, end < utf8.endIndex))
                cursor = end
            }
            let subOffsets = startBytes.map { bytePos -> Int in
                min(max(0, result.count - 1), bytePos / newCols)
            }
            return (result, subOffsets)
        }

        var combinedCells: [TerminalCell] = []
        var oldCellStarts: [Int] = []
        oldCellStarts.reserveCapacity(endOffset - startOffset + 1)
        for offset in startOffset...endOffset {
            oldCellStarts.append(combinedCells.count)
            let line = buffer[(head + offset) % historyLimit]
            combinedCells.append(contentsOf: parseLineToCells(line))
        }
        let (chunks, chunkStarts) = wrapCellsLocked(combinedCells, newCols: newCols)
        var result: [(String, Bool)] = []
        result.reserveCapacity(chunks.count)
        for (idx, chunk) in chunks.enumerated() {
            let rendered = renderCellsToString(chunk, trimAfterColumn: chunk.count)
            result.append((rendered, idx < chunks.count - 1))
        }
        let subOffsets = oldCellStarts.map { cellPos -> Int in
            var best = 0
            for (cIdx, cStart) in chunkStarts.enumerated() where cStart <= cellPos {
                best = cIdx
            }
            return best
        }
        return (result, subOffsets)
    }

    private func reflowTrailingActiveLocked(
        joinedCommittedRange: ClosedRange<Int>?,
        oldestLifetime: Int,
        newCols: Int,
        newLines: inout [String],
        newFlags: inout [Bool],
        oldToNewStart: inout [Int]
    ) {
        let baseNew = newLines.count
        if !isEditingActiveLine {
            var allASCII = isPlainASCII(activeLine)
            if allASCII, let range = joinedCommittedRange {
                for offset in range {
                    if !isPlainASCII(buffer[(head + offset) % historyLimit]) {
                        allASCII = false
                        break
                    }
                }
            }
            if allASCII {
                var combined = ""
                var startBytes: [Int] = []
                if let range = joinedCommittedRange {
                    for offset in range {
                        startBytes.append(combined.utf8.count)
                        combined.append(buffer[(head + offset) % historyLimit])
                    }
                }
                combined.append(activeLine)
                let utf8 = combined.utf8
                var slices: [String] = []
                if utf8.isEmpty {
                    slices = [""]
                } else {
                    var cursor = utf8.startIndex
                    while cursor < utf8.endIndex {
                        let end = utf8.index(cursor, offsetBy: newCols, limitedBy: utf8.endIndex) ?? utf8.endIndex
                        slices.append(String(decoding: utf8[cursor..<end], as: UTF8.self))
                        cursor = end
                    }
                }
                if let range = joinedCommittedRange {
                    for (localIdx, offset) in range.enumerated() {
                        let chunkIdx = min(slices.count - 1, startBytes[localIdx] / newCols)
                        oldToNewStart[offset] = oldestLifetime + baseNew + chunkIdx
                    }
                }
                for i in 0..<(slices.count - 1) {
                    newLines.append(slices[i])
                    newFlags.append(true)
                }
                activeLine = slices.last ?? ""
                activeLineCols = activeLine.utf8.count
                activeLineSoftWrapped = false
                return
            }
        }

        // General cell-based path for styled/Unicode or editing active lines
        var combinedCells: [TerminalCell] = []
        var oldCellStarts: [Int] = []
        if let range = joinedCommittedRange {
            for offset in range {
                oldCellStarts.append(combinedCells.count)
                combinedCells.append(contentsOf: parseLineToCells(buffer[(head + offset) % historyLimit]))
            }
        }
        let prefixCount = combinedCells.count
        let cursorLogicalCell: Int
        if isEditingActiveLine {
            var activeRowCells = activeCells
            if cursorCol > activeRowCells.count {
                activeRowCells.append(contentsOf: repeatElement(TerminalCell(char: " "), count: cursorCol - activeRowCells.count))
            }
            cursorLogicalCell = prefixCount + cursorCol
            combinedCells.append(contentsOf: activeRowCells)
            // If belowActiveRows exist and activeLineSoftWrapped was true, append soft-joined rows
            var belowIdx = 0
            if activeLineSoftWrapped {
                while belowIdx < belowActiveRows.count {
                    combinedCells.append(contentsOf: belowActiveRows[belowIdx])
                    let contSoft = belowIdx < belowActiveSoftWrapped.count ? belowActiveSoftWrapped[belowIdx] : false
                    belowIdx += 1
                    if !contSoft { break }
                }
            }
            let remainingBelow = Array(belowActiveRows.dropFirst(belowIdx))
            let remainingSoft = Array(belowActiveSoftWrapped.dropFirst(belowIdx))

            let (chunks, chunkStarts) = wrapCellsLocked(combinedCells, newCols: newCols)
            var cursorChunkIdx = chunks.count - 1
            for (cIdx, cStart) in chunkStarts.enumerated() where cStart <= cursorLogicalCell {
                cursorChunkIdx = cIdx
            }
            if let range = joinedCommittedRange {
                for (localIdx, offset) in range.enumerated() {
                    let cellPos = oldCellStarts[localIdx]
                    var best = 0
                    for (cIdx, cStart) in chunkStarts.enumerated() where cStart <= cellPos {
                        best = cIdx
                    }
                    oldToNewStart[offset] = oldestLifetime + baseNew + min(best, cursorChunkIdx)
                }
            }
            for i in 0..<cursorChunkIdx {
                newLines.append(renderCellsToString(chunks[i], trimAfterColumn: chunks[i].count))
                newFlags.append(true)
            }
            activeCells = chunks[cursorChunkIdx]
            cursorCol = max(0, min(activeCells.count, cursorLogicalCell - chunkStarts[cursorChunkIdx]))
            activeLineSoftWrapped = (cursorChunkIdx < chunks.count - 1)

            var rebuiltBelow: [[TerminalCell]] = []
            var rebuiltBelowSoft: [Bool] = []
            if cursorChunkIdx + 1 < chunks.count {
                for i in (cursorChunkIdx + 1)..<chunks.count {
                    rebuiltBelow.append(chunks[i])
                    rebuiltBelowSoft.append(i < chunks.count - 1)
                }
            }
            for (idx, row) in remainingBelow.enumerated() {
                let (subChunks, _) = wrapCellsLocked(row, newCols: newCols)
                let wasSoft = idx < remainingSoft.count ? remainingSoft[idx] : false
                for (sIdx, sub) in subChunks.enumerated() {
                    rebuiltBelow.append(sub)
                    rebuiltBelowSoft.append(sIdx < subChunks.count - 1 ? true : wasSoft)
                }
            }
            belowActiveRows = rebuiltBelow
            belowActiveSoftWrapped = rebuiltBelowSoft
        } else {
            let activeParsed = parseLineToCells(activeLine)
            combinedCells.append(contentsOf: activeParsed)
            let (chunks, chunkStarts) = wrapCellsLocked(combinedCells, newCols: newCols)
            if let range = joinedCommittedRange {
                for (localIdx, offset) in range.enumerated() {
                    let cellPos = oldCellStarts[localIdx]
                    var best = 0
                    for (cIdx, cStart) in chunkStarts.enumerated() where cStart <= cellPos {
                        best = cIdx
                    }
                    oldToNewStart[offset] = oldestLifetime + baseNew + best
                }
            }
            for i in 0..<(chunks.count - 1) {
                newLines.append(renderCellsToString(chunks[i], trimAfterColumn: chunks[i].count))
                newFlags.append(true)
            }
            let lastChunk = chunks.last ?? []
            activeCells = lastChunk
            cursorCol = lastChunk.count
            isEditingActiveLine = true
            activeLine = ""
            activeLineCols = 0
            activeLineSoftWrapped = false
        }
    }

    /// Extracts plain-text output for a specific OSC 133 `CommandExecutionRecord` from the current buffer window.
    public func extractOSC133CommandOutput(for record: CommandExecutionRecord) -> String? {
        lock.lock()
        let totalCommitted = Int(_totalCommittedCount)
        let retainedCount = count
        let oldestLifetimeIndex = max(0, totalCommitted - retainedCount)
        let startIdx = max(0, record.outputStartLine - oldestLifetimeIndex)
        let rawEndLifetime = record.outputEndLine ?? totalCommitted
        let endIdx = min(retainedCount, max(startIdx, rawEndLifetime - oldestLifetimeIndex))
        guard startIdx < endIdx else {
            lock.unlock()
            return nil
        }
        var rawLines: [String] = []
        var softFlags: [Bool] = []
        rawLines.reserveCapacity(endIdx - startIdx)
        softFlags.reserveCapacity(endIdx - startIdx)
        for offset in startIdx..<endIdx {
            let bufIndex = (head + offset) % historyLimit
            rawLines.append(buffer[bufIndex])
            softFlags.append(softWrappedFlags[bufIndex])
        }
        lock.unlock()

        var combined = ""
        for (idx, line) in rawLines.enumerated() {
            let plain = line.contains("\u{1B}") ? vtParser.parseANSI(line).map(\.text).joined() : line
            combined.append(plain)
            if idx < rawLines.count - 1 && !softFlags[idx] {
                combined.append("\n")
            }
        }
        let cleaned = combined.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// Extracts plain-text output for the most recent completed OSC 133 command execution record.
    public func extractLastOSC133CommandOutput() -> String? {
        guard let last = shellIntegration.lastCompletedRecord else { return nil }
        return extractOSC133CommandOutput(for: last)
    }

    /// Exports the current scrollback and active screen contents as a clean transcript string.
    /// - Parameter includeANSI: When `false` (default), strips ANSI/VT escape sequences; when `true`, preserves raw ANSI sequences.
    /// - Returns: Joined transcript text with soft-wrapped physical lines seamlessly re-joined into logical lines.
    public func exportTranscript(includeANSI: Bool = false) -> String {
        lock.lock()
        var rawLines: [String] = []
        var softFlags: [Bool] = []
        if let grid = screen {
            rawLines = grid.map { renderCellsToString($0) }
            while let last = rawLines.last, last.isEmpty {
                rawLines.removeLast()
            }
            softFlags = [Bool](repeating: false, count: rawLines.count)
        } else {
            let trailing = activeRenderedLines()
            rawLines.reserveCapacity(count + trailing.count)
            softFlags.reserveCapacity(count + trailing.count)
            for i in 0..<count {
                let idx = (head + i) % historyLimit
                rawLines.append(buffer[idx])
                softFlags.append(softWrappedFlags[idx])
            }
            for (idx, line) in trailing.enumerated() {
                rawLines.append(line)
                if idx == 0 && trailing.count > 1 {
                    softFlags.append(activeLineSoftWrapped)
                } else if idx > 0 && idx - 1 < belowActiveSoftWrapped.count {
                    softFlags.append(belowActiveSoftWrapped[idx - 1])
                } else {
                    softFlags.append(false)
                }
            }
        }
        lock.unlock()

        guard !rawLines.isEmpty else { return "" }
        var output = ""
        let approxBytes = rawLines.reduce(0) { $0 + $1.utf8.count + 1 }
        output.reserveCapacity(approxBytes)

        for idx in 0..<rawLines.count {
            let raw = rawLines[idx]
            if includeANSI || !raw.utf8.contains(0x1B) {
                output.append(raw)
            } else {
                for span in vtParser.parseANSI(raw) {
                    output.append(span.text)
                }
            }
            if idx < rawLines.count - 1 && !softFlags[idx] {
                output.append("\n")
            }
        }
        return output
    }
}
