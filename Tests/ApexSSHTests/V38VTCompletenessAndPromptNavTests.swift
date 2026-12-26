import XCTest
import AppKit
@testable import ApexCore
@testable import ApexSSH
@testable import ApexTerminal
@testable import ApexUI

/// v1.38.0 VT220/xterm Protocol Completeness & Prompt Mark Navigation TDD Suite.
/// Covers:
/// - `DEC ?1004` Focus In / Focus Out reporting & `NativeTerminalView` focus deduplication
/// - `DEC ?7` (`DECAWM`) Auto-Wrap Mode in normal & alternate screen buffers (ASCII + CJK + RIS/DECSTR)
/// - `DEC ?6` (`DECOM`) Origin Mode with `DECSTBM` scroll regions (`CUP`, `HVP`, `VPA`, homing, clamping)
/// - Programmable Horizontal Tab Stops (`HTS` `ESC H`, `TBC` `CSI 0 g` / `CSI 3 g`, `CHT` `CSI Ps I`, `CBT` `CSI Ps Z`, inline 512-col bitset + >512-col resize extension)
/// - `OSC 0` / `OSC 2` Dynamic Window Title tracking (BEL/ST, byte-by-byte fragmentation, control-char sanitization, 256-char cap, lock-free callback, RIS reset)
/// - iTerm2-style Prompt Marks Navigation (`jumpToPreviousCommandPrompt` / `jumpToNextCommandPrompt`, `⌘↑`/`⌘↓`, `.aetherTermJumpPreviousPrompt`/`.aetherTermJumpNextPrompt` active-pane scoping, transient gutter highlight)
final class V38VTCompletenessAndPromptNavTests: XCTestCase {

    // MARK: - Helpers

    private func plainText(of line: String) -> String {
        let parser = VTParser()
        return line.contains("\u{1B}") ? parser.parseANSI(line).map(\.text).joined() : line
    }

    private func plainLines(of buffer: TerminalRingBuffer) -> [String] {
        buffer.allLines().map { plainText(of: $0) }
    }

    private func plainScreenLines(of buffer: TerminalRingBuffer) -> [String] {
        (buffer.screenLines ?? []).map { plainText(of: $0) }
    }

    // MARK: - 1. DEC ?1004 Focus Reporting (RingBuffer)

    func testV38_DEC1004_FocusReportingToggleEncodeAndResets() {
        let buffer = TerminalRingBuffer(maxLines: 100)
        XCTAssertFalse(buffer.isFocusReportingEnabled)
        XCTAssertNil(buffer.encodeFocusEvent(focused: true))
        XCTAssertNil(buffer.encodeFocusEvent(focused: false))

        // Enable via combined DEC private mode sequence fragmented byte-by-byte
        let enableSeq = "\u{1B}[?1000;1004;1006h"
        for byte in enableSeq.utf8 {
            buffer.appendData(Data([byte]))
        }
        buffer.finishStream()

        XCTAssertTrue(buffer.isFocusReportingEnabled)
        XCTAssertEqual(buffer.mouseTrackingMode, 1000)
        XCTAssertTrue(buffer.isSGRMouseEnabled)
        XCTAssertEqual(buffer.encodeFocusEvent(focused: true), Data("\u{1B}[I".utf8))
        XCTAssertEqual(buffer.encodeFocusEvent(focused: false), Data("\u{1B}[O".utf8))

        // Disable ?1004l independently without disturbing ?1000 / ?1006
        buffer.appendStream("\u{1B}[?1004l")
        XCTAssertFalse(buffer.isFocusReportingEnabled)
        XCTAssertEqual(buffer.mouseTrackingMode, 1000)
        XCTAssertTrue(buffer.isSGRMouseEnabled)
        XCTAssertNil(buffer.encodeFocusEvent(focused: true))

        // Re-enable and verify DECSTR (CSI ! p) soft reset clears ?1004
        buffer.appendStream("\u{1B}[?1004h")
        XCTAssertTrue(buffer.isFocusReportingEnabled)
        buffer.appendStream("\u{1B}[!p")
        XCTAssertFalse(buffer.isFocusReportingEnabled, "DECSTR (!p) must reset DEC ?1004 to false")
        XCTAssertNil(buffer.encodeFocusEvent(focused: false))

        // Re-enable and verify RIS (ESC c) full reset clears ?1004
        buffer.appendStream("\u{1B}[?1004h")
        XCTAssertTrue(buffer.isFocusReportingEnabled)
        buffer.appendStream("\u{1B}c")
        XCTAssertFalse(buffer.isFocusReportingEnabled, "RIS (ESC c) must reset DEC ?1004 to false")
        XCTAssertNil(buffer.encodeFocusEvent(focused: true))
    }

    // MARK: - 2. DEC ?7 (DECAWM Auto-Wrap Mode)

    func testV38_DEC7_DECAWM_NormalAndAlternateScreenOverwriteAndWrapRestore() {
        // 1. Normal mode: disabling ?7l overwrites rightmost column (cols - 1) in place without soft-wrapping
        let normal = TerminalRingBuffer(maxLines: 100)
        normal.setDimensions(columns: 8, rows: 5)
        XCTAssertTrue(normal.isAutoWrapEnabled)

        normal.appendStream("\u{1B}[?7l")
        XCTAssertFalse(normal.isAutoWrapEnabled)

        normal.appendStream("12345678XYZ")
        XCTAssertEqual(normal.committedLineCount, 0, "DECAWM off must not commit a soft-wrapped line")
        XCTAssertEqual(plainLines(of: normal), ["1234567Z"])
        XCTAssertEqual(normal.cursorColumn, 7, "Cursor must stay clamped at cols - 1 when DECAWM is off")

        // Pending-wrap cancellation: write exact width while ?7h is on, then send ?7l and write another char
        normal.appendStream("\u{1B}[?7h\r\nABCDEFGH\u{1B}[?7l!")
        XCTAssertEqual(plainLines(of: normal), ["1234567Z", "ABCDEFG!"])
        XCTAssertEqual(normal.cursorColumn, 7)

        // Wide CJK glyph at right margin with DECAWM off must never split or overflow columns
        normal.appendStream("\r\n1234567中")
        XCTAssertEqual(plainLines(of: normal).last, "123456中")
        normal.appendStream("Q")
        XCTAssertEqual(plainLines(of: normal).last, "123456 Q", "Overwriting continuation half of wide glyph at right margin must clear wide glyph cleanly")

        // Re-enable ?7h restores standard soft-wrapping
        normal.appendStream("\u{1B}[?7h\r\n12345678XYZ")
        let afterRestore = plainLines(of: normal)
        XCTAssertEqual(Array(afterRestore.suffix(2)), ["12345678", "XYZ"])

        // 2. Alternate screen mode: ?7l overwrites cell at cols - 1 on same row without advancing row
        let alt = TerminalRingBuffer(maxLines: 100)
        alt.setDimensions(columns: 6, rows: 4)
        alt.appendStream("\u{1B}[?1049h\u{1B}[?7lABCDEF987")
        XCTAssertEqual(alt.cursorPosition.row, 0)
        XCTAssertEqual(alt.cursorPosition.column, 5)
        XCTAssertEqual(plainScreenLines(of: alt)[0], "ABCDE7")
        XCTAssertEqual(plainScreenLines(of: alt)[1], "")

        // DECSTR (!p) and RIS (ESC c) reset DECAWM back to true
        alt.appendStream("\u{1B}[!p")
        XCTAssertTrue(alt.isAutoWrapEnabled, "DECSTR (!p) must restore DECAWM to true")
        alt.appendStream("\u{1B}[1;1HABCDEF98")
        XCTAssertEqual(plainScreenLines(of: alt)[0], "ABCDEF")
        XCTAssertEqual(plainScreenLines(of: alt)[1], "98")

        alt.appendStream("\u{1B}[?7l")
        XCTAssertFalse(alt.isAutoWrapEnabled)
        alt.appendStream("\u{1B}c")
        XCTAssertTrue(alt.isAutoWrapEnabled, "RIS (ESC c) must restore DECAWM to true")
    }

    // MARK: - 3. DEC ?6 (DECOM Origin Mode)

    func testV38_DEC6_DECOM_OriginModeHomingRelativePositioningAndClamping() {
        let buffer = TerminalRingBuffer(maxLines: 100)
        buffer.setDimensions(columns: 12, rows: 10)
        XCTAssertFalse(buffer.isOriginModeEnabled)

        buffer.appendStream("\u{1B}[?1049h")
        // Set scroll region rows 3..7 (1-based) => 0-based 2...6
        buffer.appendStream("\u{1B}[3;7r")
        XCTAssertEqual(buffer.cursorPosition.row, 0)
        XCTAssertEqual(buffer.cursorPosition.column, 0)

        // Move elsewhere, then enable DECOM (?6h) -> must home cursor to (scrollRegionTop, 0) == (2, 0)
        buffer.appendStream("\u{1B}[9;9H")
        XCTAssertEqual(buffer.cursorPosition.row, 8)
        XCTAssertEqual(buffer.cursorPosition.column, 8)

        buffer.appendStream("\u{1B}[?6h")
        XCTAssertTrue(buffer.isOriginModeEnabled)
        XCTAssertEqual(buffer.cursorPosition.row, 2, "CSI ? 6 h must home cursor row to scrollRegionTop")
        XCTAssertEqual(buffer.cursorPosition.column, 0, "CSI ? 6 h must home cursor col to 0")

        // CUP (H) and HVP (f) interpret 1-based row relative to scrollTop (2) and clamp to 2...6
        buffer.appendStream("\u{1B}[1;4HTOP_REG")
        XCTAssertEqual(plainScreenLines(of: buffer)[2], "   TOP_REG")
        buffer.appendStream("\u{1B}[2;2fROW2")
        XCTAssertEqual(buffer.cursorPosition.row, 3)
        XCTAssertEqual(plainScreenLines(of: buffer)[3], " ROW2")

        // Out-of-range CUP / HVP / VPA clamps strictly to scrollRegionBottom (6), never leaking to rows 7..9
        buffer.appendStream("\u{1B}[99;3HBOT")
        XCTAssertEqual(buffer.cursorPosition.row, 6)
        XCTAssertEqual(plainScreenLines(of: buffer)[6], "  BOT")
        XCTAssertEqual(plainScreenLines(of: buffer)[7], "")
        XCTAssertEqual(plainScreenLines(of: buffer)[9], "")

        // VPA (d) interprets 1-based row relative to scrollTop and clamps within scrollTop...scrollBottom
        buffer.appendStream("\u{1B}[5G\u{1B}[1d")
        XCTAssertEqual(buffer.cursorPosition.row, 2)
        XCTAssertEqual(buffer.cursorPosition.column, 4)
        buffer.appendStream("\u{1B}[3d")
        XCTAssertEqual(buffer.cursorPosition.row, 4)
        XCTAssertEqual(buffer.cursorPosition.column, 4)
        buffer.appendStream("\u{1B}[50d")
        XCTAssertEqual(buffer.cursorPosition.row, 6)
        XCTAssertEqual(buffer.cursorPosition.column, 4)

        // Updating DECSTBM while DECOM is active homes cursor to the new scrollRegionTop
        buffer.appendStream("\u{1B}[5;8r")
        XCTAssertEqual(buffer.cursorPosition.row, 4)
        XCTAssertEqual(buffer.cursorPosition.column, 0)

        // Disabling DECOM (?6l) homes cursor to absolute (0, 0) and restores full-screen addressing
        buffer.appendStream("\u{1B}[2;5H\u{1B}[?6l")
        XCTAssertFalse(buffer.isOriginModeEnabled)
        XCTAssertEqual(buffer.cursorPosition.row, 0)
        XCTAssertEqual(buffer.cursorPosition.column, 0)
        buffer.appendStream("\u{1B}[10;1HFOOTER")
        XCTAssertEqual(buffer.cursorPosition.row, 9)
        XCTAssertEqual(plainScreenLines(of: buffer)[9], "FOOTER")

        // DECSTR (!p) and RIS (ESC c) reset DECOM to false
        buffer.appendStream("\u{1B}[4;8r\u{1B}[?6h")
        XCTAssertTrue(buffer.isOriginModeEnabled)
        buffer.appendStream("\u{1B}[!p")
        XCTAssertFalse(buffer.isOriginModeEnabled, "DECSTR (!p) must reset DECOM to false")

        buffer.appendStream("\u{1B}[?6h")
        XCTAssertTrue(buffer.isOriginModeEnabled)
        buffer.appendStream("\u{1B}c")
        XCTAssertFalse(buffer.isOriginModeEnabled, "RIS (ESC c) must reset DECOM to false")
    }

    // MARK: - 4. Programmable Horizontal Tab Stops (HTS, TBC, CHT, CBT, >512 Col Resize, RIS)

    func testV38_ProgrammableTabStops_HTS_TBC_CHT_CBT_LargeResizeAndRIS() {
        // 1. Alternate screen: HTS (ESC H), TBC (CSI 0 g / CSI g / CSI 3 g), CHT (CSI Ps I), CBT (CSI Ps Z)
        let alt = TerminalRingBuffer(maxLines: 100)
        alt.setDimensions(columns: 30, rows: 5)
        alt.appendStream("\u{1B}[?1049h")

        // Clear all default tab stops (CSI 3 g), then set custom stops at cols 4, 11, 19 (0-based)
        alt.appendStream("\u{1B}[3g")
        alt.appendStream("\u{1B}[1;5H\u{1B}H")   // col 4
        alt.appendStream("\u{1B}[1;12H\u{1B}H")  // col 11
        alt.appendStream("\u{1B}[1;20H\u{1B}H")  // col 19
        alt.appendStream("\u{1B}[1;1H")

        // \t jumps through custom stops 4 -> 11 -> 19 -> clamps to cols - 1 (29)
        alt.appendStream("A\tB\tC\tD\t")
        XCTAssertEqual(alt.cursorPosition.column, 29, "Tab with no remaining stop must clamp at right margin (cols - 1)")
        alt.appendStream("E")
        let row0 = plainScreenLines(of: alt)[0]
        XCTAssertEqual(Array(row0)[0], "A")
        XCTAssertEqual(Array(row0)[4], "B")
        XCTAssertEqual(Array(row0)[11], "C")
        XCTAssertEqual(Array(row0)[19], "D")
        XCTAssertEqual(Array(row0)[29], "E")

        // CHT (CSI Ps I) and CBT (CSI Ps Z) multi-stop forward/backward & clamping
        alt.appendStream("\u{1B}[2;1H")
        alt.appendStream("\u{1B}[2I") // forward 2 stops: 0 -> 4 -> 11
        XCTAssertEqual(alt.cursorPosition.column, 11)
        alt.appendStream("\u{1B}[10I") // clamps to cols - 1 = 29
        XCTAssertEqual(alt.cursorPosition.column, 29)
        alt.appendStream("\u{1B}[2Z") // backward 2 stops from 29: -> 19 -> 11
        XCTAssertEqual(alt.cursorPosition.column, 11)
        alt.appendStream("\u{1B}[Z") // default Ps=1 backward: 11 -> 4
        XCTAssertEqual(alt.cursorPosition.column, 4)
        alt.appendStream("\u{1B}[5Z") // clamps to 0
        XCTAssertEqual(alt.cursorPosition.column, 0)

        // TBC current column (CSI g and CSI 0 g): clear stop at col 11
        alt.appendStream("\u{1B}[2;12H\u{1B}[0g\u{1B}[2;1H\u{1B}[2I")
        XCTAssertEqual(alt.cursorPosition.column, 19, "Clearing stop at col 11 must cause 2nd stop from 0 to land on 19")
        alt.appendStream("\u{1B}[g\u{1B}[2;1H\u{1B}[I\u{1B}[I")
        XCTAssertEqual(alt.cursorPosition.column, 29, "Clearing stop at col 19 via CSI g must clamp next CHT to cols - 1")

        // 2. Resize beyond 512 columns (> inline UInt64x8 bitset): preserves custom stops < 30 and extends 8-col stops up to 600
        alt.setDimensions(columns: 600, rows: 5)
        alt.appendStream("\u{1B}[2;1H\u{1B}[I")
        XCTAssertEqual(alt.cursorPosition.column, 4, "Custom stop at col 4 must survive resize to 600 cols")
        alt.appendStream("\u{1B}[2;510H\t")
        XCTAssertEqual(alt.cursorPosition.column, 512, "Overflow bitset (>512 cols) must expose default tab stop at col 512")
        alt.appendStream("X\t")
        XCTAssertEqual(alt.cursorPosition.column, 520, "Overflow bitset (>512 cols) must expose default tab stop at col 520")
        alt.appendStream("\u{1B}[2Z")
        XCTAssertEqual(alt.cursorPosition.column, 504, "CBT across >512 boundary must cross back into inline word cleanly (520 -> 512 -> 504)")

        // 3. Normal mode programmable tab stops + RIS reset
        let normal = TerminalRingBuffer(maxLines: 100)
        normal.setDimensions(columns: 24, rows: 5)
        normal.appendStream("\u{1B}[3gabc\u{1B}H\r\tX\tY")
        // Stop set at col 3: \r -> col 0 -> \t -> col 3 ('X' at 3, col=4) -> \t (no more stops -> col 23, 'Y' at 23)
        let normalLine = plainLines(of: normal).first ?? ""
        XCTAssertEqual(normalLine.count, 24)
        XCTAssertEqual(String(normalLine.prefix(4)), "abcX")
        XCTAssertEqual(normalLine.last, "Y")

        // CBT and CHT in normal mode
        normal.appendStream("\r\n\u{1B}[I")
        XCTAssertEqual(normal.cursorColumn, 3)
        normal.appendStream("\u{1B}[Z")
        XCTAssertEqual(normal.cursorColumn, 0)

        // RIS (ESC c) restores default 8-column stops (8, 16, ...)
        normal.appendStream("\u{1B}c\t")
        XCTAssertEqual(normal.cursorColumn, 8, "RIS must restore default every-8th-column tab stops")
    }

    // MARK: - 5. OSC 0 / OSC 2 Dynamic Window Title Tracking

    func testV38_OSC0_And_OSC2_WindowTitleSanitizationCapFragmentationLockFreeAndRIS() {
        let buffer = TerminalRingBuffer(maxLines: 100)
        XCTAssertNil(buffer.windowTitle)

        final class TitleRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var _events: [String?] = []
            func record(_ title: String?) { lock.withLock { _events.append(title) } }
            var events: [String?] { lock.withLock { _events } }
        }
        let recorder = TitleRecorder()

        // Re-entrancy proof: callback reads buffer.windowTitle, buffer.dimensions, and buffer.allLines() safely outside locks!
        buffer.onWindowTitleChanged = { [weak buffer] newTitle in
            _ = buffer?.dimensions
            _ = buffer?.allLines()
            XCTAssertEqual(buffer?.windowTitle, newTitle)
            recorder.record(newTitle)
        }

        // 1. OSC 0 with BEL terminator
        buffer.appendStream("\u{1B}]0;ops@prod-db-01: /var/lib/postgresql\u{07}visible1\r\n")
        XCTAssertEqual(buffer.windowTitle, "ops@prod-db-01: /var/lib/postgresql")
        XCTAssertEqual(plainLines(of: buffer), ["visible1"])

        // 2. OSC 2 with ST (ESC \) terminator fragmented byte-by-byte with UTF-8 CJK
        let fragmentedOSC2 = "\u{1B}]2;集群节点-东京 🚀 vim\u{1B}\\visible2\r\n"
        for byte in fragmentedOSC2.utf8 {
            buffer.appendData(Data([byte]))
        }
        buffer.finishStream()
        XCTAssertEqual(buffer.windowTitle, "集群节点-东京 🚀 vim")
        XCTAssertEqual(plainLines(of: buffer), ["visible1", "visible2"])

        // 3. OSC 1 (icon name only) must NOT overwrite windowTitle
        buffer.appendStream("\u{1B}]1;icon-only\u{07}")
        XCTAssertEqual(buffer.windowTitle, "集群节点-东京 🚀 vim")

        // 4. Control character & bidi sanitization + 256-character cap
        let dirtyLongTitle = "  \u{01}\u{07}Safe\u{1F}\u{7F}\u{202E}Title-" + String(repeating: "A", count: 300)
        // Note: use ST (\u{1B}\) so embedded \u{07} would terminate if unescaped; test C0 controls other than BEL/ESC inside BEL-terminated OSC
        let c0AndLongTitle = "  \u{01}\u{02}\u{08}Clean\u{1F}\u{7F}\u{202E}Head-" + String(repeating: "Z", count: 300)
        _ = dirtyLongTitle
        buffer.appendStream("\u{1B}]2;\(c0AndLongTitle)\u{07}")
        let sanitized = buffer.windowTitle
        XCTAssertNotNil(sanitized)
        XCTAssertEqual(sanitized?.count, 256, "Window title must be capped at 256 characters")
        XCTAssertTrue(sanitized?.hasPrefix("CleanHead-ZZZZ") == true, "Control & bidi chars must be stripped: \(sanitized ?? "")")

        // 5. Empty OSC 0 ; BEL clears windowTitle to nil
        buffer.appendStream("\u{1B}]0;\u{07}")
        XCTAssertNil(buffer.windowTitle)

        // 6. Set title again, then RIS (ESC c) resets windowTitle to nil and notifies listener
        buffer.appendStream("\u{1B}]0;before-reset\u{07}")
        XCTAssertEqual(buffer.windowTitle, "before-reset")
        buffer.appendStream("\u{1B}c")
        XCTAssertNil(buffer.windowTitle)

        XCTAssertEqual(
            recorder.events,
            [
                "ops@prod-db-01: /var/lib/postgresql",
                "集群节点-东京 🚀 vim",
                sanitized,
                nil,
                "before-reset",
                nil
            ]
        )
    }

    // MARK: - 6. NativeTerminalView Focus Reporting Deduplication & Multi-Pane Isolation

    @MainActor
    func testV38_NativeTerminalView_FocusReportingDeduplicationAndPaneIsolation() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: true
        )
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let paneA = NativeTerminalScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 600))
        let paneB = NativeTerminalScrollView(frame: NSRect(x: 400, y: 0, width: 400, height: 600))
        container.addSubview(paneA)
        container.addSubview(paneB)
        window.contentView = container

        let bufA = TerminalRingBuffer(maxLines: 100)
        let bufB = TerminalRingBuffer(maxLines: 100)
        paneA.terminalView.ringBuffer = bufA
        paneB.terminalView.ringBuffer = bufB

        var inputsA: [String] = []
        var inputsB: [String] = []
        paneA.terminalView.onInput = { inputsA.append(String(decoding: $0, as: UTF8.self)) }
        paneB.terminalView.onInput = { inputsB.append(String(decoding: $0, as: UTF8.self)) }

        // 1. Focus transitions while ?1004 is disabled send nothing
        XCTAssertTrue(window.makeFirstResponder(paneA.terminalView))
        XCTAssertTrue(inputsA.isEmpty)

        // 2. Enable ?1004 on BOTH panes while paneA is already focused
        bufA.appendStream("\u{1B}[?1004h")
        bufB.appendStream("\u{1B}[?1004h")

        // Duplicate becomeFirstResponder / didBecomeKey while paneA is already focused must NOT spam ESC [ I
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        XCTAssertTrue(inputsA.isEmpty, "Already-focused pane must not emit duplicate FocusIn on redundant didBecomeKey")
        XCTAssertTrue(inputsB.isEmpty, "Unfocused sibling paneB must never emit FocusIn on window key notification")

        // 3. Window resigns key -> ONLY focused paneA emits ESC [ O once; repeated resign does NOT spam
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        XCTAssertEqual(inputsA, ["\u{1B}[O"])
        XCTAssertTrue(inputsB.isEmpty)

        // 4. Window regains key -> ONLY focused paneA emits ESC [ I once; repeated becomeKey does NOT spam
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        XCTAssertEqual(inputsA, ["\u{1B}[O", "\u{1B}[I"])
        XCTAssertTrue(inputsB.isEmpty)

        // 5. Switch first responder from paneA to paneB -> paneA emits ESC [ O, paneB emits ESC [ I
        XCTAssertTrue(window.makeFirstResponder(paneB.terminalView))
        XCTAssertEqual(inputsA, ["\u{1B}[O", "\u{1B}[I", "\u{1B}[O"])
        XCTAssertEqual(inputsB, ["\u{1B}[I"])

        paneA.tearDown()
        paneB.tearDown()
        window.contentView = nil
    }

    // MARK: - 7. iTerm2-Style Prompt Marks Navigation (⌘↑ / ⌘↓, Notifications, Gutter Highlight)

    @MainActor
    func testV38_PromptMarksNavigation_MethodsKeyDownNotificationsAndGutterHighlight() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 220),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: true
        )
        let splitContainer = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 220))
        let activeScroll = NativeTerminalScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 220))
        let inactiveScroll = NativeTerminalScrollView(frame: NSRect(x: 400, y: 0, width: 400, height: 220))
        splitContainer.addSubview(activeScroll)
        splitContainer.addSubview(inactiveScroll)
        window.contentView = splitContainer

        let activeBuffer = TerminalRingBuffer(maxLines: 300)
        let inactiveBuffer = TerminalRingBuffer(maxLines: 300)
        activeScroll.terminalView.ringBuffer = activeBuffer
        inactiveScroll.terminalView.ringBuffer = inactiveBuffer

        func populateCommands(into buf: TerminalRingBuffer) {
            for idx in 1...3 {
                buf.appendStream("\u{1B}]133;A\u{07}$ \u{1B}]133;B\u{07}cmd-\(idx)\u{1B}]133;C\u{07}\n")
                for line in 1...14 {
                    buf.appendStream("cmd-\(idx)-output-\(line)\n")
                }
                buf.appendStream("\u{1B}]133;D;\(idx == 2 ? 1 : 0)\u{07}")
            }
            buf.appendStream("\u{1B}]133;A\u{07}$ \u{1B}]133;B\u{07}")
        }

        populateCommands(into: activeBuffer)
        populateCommands(into: inactiveBuffer)
        activeScroll.terminalView.refresh()
        inactiveScroll.terminalView.refresh()

        let prompts = activeBuffer.shellIntegration.allPromptLines()
        XCTAssertEqual(prompts.count, 4) // 3 executed commands + 1 active prompt at bottom

        XCTAssertTrue(window.makeFirstResponder(activeScroll.terminalView))

        // 1. Direct jumpToPreviousCommandPrompt / jumpToNextCommandPrompt + transient gutter highlight
        XCTAssertNil(activeScroll.terminalView.highlightedPromptLine)
        XCTAssertTrue(activeScroll.terminalView.jumpToPreviousCommandPrompt())
        XCTAssertEqual(activeScroll.terminalView.currentTopVisibleLineIndex(), prompts[2])
        XCTAssertEqual(activeScroll.terminalView.highlightedPromptLine, prompts[2])

        // Verify gutter rendering executes cleanly while transient prompt highlight is active
        activeScroll.terminalView.displayIfNeeded()

        XCTAssertTrue(activeScroll.terminalView.jumpToPreviousCommandPrompt())
        XCTAssertEqual(activeScroll.terminalView.currentTopVisibleLineIndex(), prompts[1])
        XCTAssertEqual(activeScroll.terminalView.highlightedPromptLine, prompts[1])

        XCTAssertTrue(activeScroll.terminalView.jumpToNextCommandPrompt())
        XCTAssertEqual(activeScroll.terminalView.currentTopVisibleLineIndex(), prompts[2])
        XCTAssertEqual(activeScroll.terminalView.highlightedPromptLine, prompts[2])

        // 2. Notification scoping: .aetherTermJumpPreviousPrompt / .aetherTermJumpNextPrompt affect ONLY activeScroll
        let inactiveBefore = inactiveScroll.terminalView.currentTopVisibleLineIndex()
        NotificationCenter.default.post(name: .aetherTermJumpPreviousPrompt, object: nil)
        XCTAssertEqual(activeScroll.terminalView.currentTopVisibleLineIndex(), prompts[1])
        XCTAssertEqual(inactiveScroll.terminalView.currentTopVisibleLineIndex(), inactiveBefore, "Unfocused sibling pane must ignore prompt jump notification")
        XCTAssertNil(inactiveScroll.terminalView.highlightedPromptLine)

        NotificationCenter.default.post(name: .aetherTermJumpNextPrompt, object: nil)
        XCTAssertEqual(activeScroll.terminalView.currentTopVisibleLineIndex(), prompts[2])

        // 3. KeyDown ⌘↑ (keyCode 126) and ⌘↓ (keyCode 125) navigate prompts without sending escape sequences to PTY
        var ptySent: [Data] = []
        activeScroll.terminalView.onInput = { ptySent.append($0) }

        let cmdUp = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: 126
        ))
        let cmdDown = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: 125
        ))

        activeScroll.terminalView.keyDown(with: cmdUp)
        XCTAssertEqual(activeScroll.terminalView.currentTopVisibleLineIndex(), prompts[1])
        XCTAssertTrue(ptySent.isEmpty, "⌘↑ prompt navigation must never leak bytes into PTY input")

        activeScroll.terminalView.keyDown(with: cmdDown)
        XCTAssertEqual(activeScroll.terminalView.currentTopVisibleLineIndex(), prompts[2])
        XCTAssertTrue(ptySent.isEmpty, "⌘↓ prompt navigation must never leak bytes into PTY input")

        // 4. Alternate screen (?1049h) disables prompt mark navigation
        activeBuffer.appendStream("\u{1B}[?1049h")
        activeScroll.terminalView.refresh()
        XCTAssertFalse(activeScroll.terminalView.jumpToPreviousCommandPrompt())
        XCTAssertFalse(activeScroll.terminalView.jumpToNextCommandPrompt())

        activeScroll.tearDown()
        inactiveScroll.tearDown()
        window.contentView = nil
    }

    // MARK: - 8. TerminalPaneItem <-> RingBuffer Dynamic Title Integration & Teardown

    @MainActor
    func testV38_TerminalPaneItem_BindsRingBufferWindowTitleCallbackAndClearsOnTearDown() async {
        let session = Session(
            name: "prod-gateway",
            host: "198.51.100.42",
            port: 22,
            username: "ops",
            authMethod: .agent
        )
        let mockClient = MockSSHSession(session: session)
        let pane = TerminalPaneItem(
            session: session,
            sshClient: mockClient,
            title: session.name
        )

        XCTAssertNil(pane.dynamicTerminalTitle)

        // Duplicate session name is suppressed automatically
        pane.ringBuffer.appendStream("\u{1B}]2;prod-gateway\u{07}")
        XCTAssertNil(pane.dynamicTerminalTitle)

        // Distinct OSC 2 title from main thread updates dynamicTerminalTitle immediately
        pane.ringBuffer.appendStream("\u{1B}]2;ops@prod-gateway: /etc/nginx\u{07}")
        XCTAssertEqual(pane.dynamicTerminalTitle, "ops@prod-gateway: /etc/nginx")

        // Background PTY output thread updates dynamicTerminalTitle via @MainActor dispatch
        await Task.detached { [ringBuffer = pane.ringBuffer] in
            ringBuffer.appendData(Data("\u{1B}]0;htop — load 0.42\u{07}".utf8))
            ringBuffer.finishStream()
        }.value
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(pane.dynamicTerminalTitle, "htop — load 0.42")

        // RIS (ESC c) resets title to nil
        pane.ringBuffer.appendStream("\u{1B}c")
        XCTAssertNil(pane.dynamicTerminalTitle)

        // Re-populate then verify tearDown() clears dynamicTerminalTitle and detaches callback
        pane.ringBuffer.appendStream("\u{1B}]2;vim /etc/hosts\u{07}")
        XCTAssertEqual(pane.dynamicTerminalTitle, "vim /etc/hosts")
        pane.tearDown()
        XCTAssertNil(pane.dynamicTerminalTitle)
        XCTAssertNil(pane.ringBuffer.onWindowTitleChanged)
    }
}
