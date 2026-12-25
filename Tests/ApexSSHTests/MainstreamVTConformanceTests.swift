import XCTest
import AppKit
@testable import ApexCore
@testable import ApexSSH
@testable import ApexTerminal

/// Mainstream VT100 / VT220 / xterm / Ghostty / iTerm2 conformance test suite (`TC-VT-01` .. `TC-VT-12`).
/// Strictly deterministic, 0 network, aligned with implemented `TerminalRingBuffer` and `NativeTerminalView` behavior.
final class MainstreamVTConformanceTests: XCTestCase {

    // MARK: - Helpers

    private func plainText(of line: String) -> String {
        let parser = VTParser()
        return line.contains("\u{1B}") ? parser.parseANSI(line).map(\.text).joined() : line
    }

    private func plainScreenLines(of buffer: TerminalRingBuffer) -> [String] {
        (buffer.screenLines ?? []).map { plainText(of: $0) }
    }

    /// Creates a synthetic middle-button (`buttonNumber == 2`) mouse event via CoreGraphics.
    @MainActor
    private func makeMiddleMouseEvent(
        type: CGEventType,
        location: NSPoint,
        flags: CGEventFlags = []
    ) -> NSEvent? {
        guard let cgEvent = CGEvent(
            mouseEventSource: nil,
            mouseType: type,
            mouseCursorPosition: CGPoint(x: location.x, y: location.y),
            mouseButton: .center
        ) else {
            return nil
        }
        cgEvent.flags = flags
        return NSEvent(cgEvent: cgEvent)
    }

    // MARK: - TC-VT-01: Complete Cursor Movement Matrix (CUP/HVP/CUU/CUD/CUF/CUB/CNL/CPL/CHA/VPA)

    func testTC_VT_01_CursorMovementBoundsAndDefaults() {
        // 1. Alternate-screen full 2D cursor matrix
        let alt = TerminalRingBuffer(maxLines: 200)
        alt.setDimensions(columns: 10, rows: 5)
        alt.appendStream("\u{1B}[?1049h")

        // CUP / HVP with 0-default & empty params -> (0, 0)
        alt.appendStream("\u{1B}[3;4H")
        XCTAssertEqual(alt.cursorPosition.row, 2)
        XCTAssertEqual(alt.cursorPosition.column, 3)

        alt.appendStream("\u{1B}[0;0H")
        XCTAssertEqual(alt.cursorPosition.row, 0)
        XCTAssertEqual(alt.cursorPosition.column, 0)

        alt.appendStream("\u{1B}[;f")
        XCTAssertEqual(alt.cursorPosition.row, 0)
        XCTAssertEqual(alt.cursorPosition.column, 0)

        // HVP out-of-bounds clamps to (rows-1, cols-1)
        alt.appendStream("\u{1B}[99999;99999f")
        XCTAssertEqual(alt.cursorPosition.row, 4)
        XCTAssertEqual(alt.cursorPosition.column, 9)

        // CUU (A), CUB (D) with clamping at 0
        alt.appendStream("\u{1B}[2A\u{1B}[3D")
        XCTAssertEqual(alt.cursorPosition.row, 2)
        XCTAssertEqual(alt.cursorPosition.column, 6)
        alt.appendStream("\u{1B}[99A\u{1B}[99D")
        XCTAssertEqual(alt.cursorPosition.row, 0)
        XCTAssertEqual(alt.cursorPosition.column, 0)

        // CUD (B), CUF (C) with clamping at max
        alt.appendStream("\u{1B}[2B\u{1B}[4C")
        XCTAssertEqual(alt.cursorPosition.row, 2)
        XCTAssertEqual(alt.cursorPosition.column, 4)

        // CNL (E) moves down N and resets column to 0
        alt.appendStream("\u{1B}[2E")
        XCTAssertEqual(alt.cursorPosition.row, 4)
        XCTAssertEqual(alt.cursorPosition.column, 0)

        // Move right then CPL (F) moves up N and resets column to 0
        alt.appendStream("\u{1B}[5C\u{1B}[3F")
        XCTAssertEqual(alt.cursorPosition.row, 1)
        XCTAssertEqual(alt.cursorPosition.column, 0)

        // CHA (G) sets column (1-based) and VPA (d) sets row (1-based)
        alt.appendStream("\u{1B}[7G\u{1B}[4d")
        XCTAssertEqual(alt.cursorPosition.row, 3)
        XCTAssertEqual(alt.cursorPosition.column, 6)

        // CHA/VPA 0 defaults to 1 (index 0) and huge clamps to bounds
        alt.appendStream("\u{1B}[0G\u{1B}[0d")
        XCTAssertEqual(alt.cursorPosition.row, 0)
        XCTAssertEqual(alt.cursorPosition.column, 0)
        alt.appendStream("\u{1B}[500G\u{1B}[500d")
        XCTAssertEqual(alt.cursorPosition.row, 4)
        XCTAssertEqual(alt.cursorPosition.column, 9)

        // 2. Normal-mode cursor movement (CUF/CUB/CHA/CUP/CUU/CUD/CNL/CPL)
        let normal = TerminalRingBuffer(maxLines: 200)
        normal.setDimensions(columns: 20, rows: 10)
        normal.appendStream("line0\r\nline1\r\nabcdef")
        XCTAssertEqual(normal.cursorColumn, 6)
        normal.appendStream("\u{1B}[2D")
        XCTAssertEqual(normal.cursorColumn, 4)
        normal.appendStream("\u{1B}[999C")
        XCTAssertEqual(normal.cursorColumn, 19)
        normal.appendStream("\u{1B}[3G")
        XCTAssertEqual(normal.cursorColumn, 2)
        normal.appendStream("\u{1B}[1;5H")
        XCTAssertEqual(normal.cursorColumn, 4)
        // CPL moves up to line1 and resets column to 0; CNL moves back down
        normal.appendStream("\u{1B}[1F")
        XCTAssertEqual(normal.cursorColumn, 0)
        normal.appendStream("X")
        normal.appendStream("\u{1B}[1E")
        XCTAssertEqual(normal.cursorColumn, 0)
        let lines = normal.allLines().map { plainText(of: $0) }
        XCTAssertTrue(lines.contains("Xine1"), "Expected edited line1, got: \(lines)")
    }

    // MARK: - TC-VT-02: DECSC/DECRC (ESC 7/8) & CSI s/u Save/Restore + Resize Clamp

    func testTC_VT_02_DECSC_DECRC_And_CSISaveRestore() {
        let buffer = TerminalRingBuffer(maxLines: 200)
        buffer.setDimensions(columns: 20, rows: 10)
        buffer.appendStream("\u{1B}[?1049h")

        // ESC 7 / ESC 8
        buffer.appendStream("\u{1B}[4;8H\u{1B}7")
        buffer.appendStream("\u{1B}[1;1H")
        XCTAssertEqual(buffer.cursorPosition.row, 0)
        XCTAssertEqual(buffer.cursorPosition.column, 0)
        buffer.appendStream("\u{1B}8")
        XCTAssertEqual(buffer.cursorPosition.row, 3)
        XCTAssertEqual(buffer.cursorPosition.column, 7)

        // CSI s / CSI u
        buffer.appendStream("\u{1B}[9;18H\u{1B}[s")
        buffer.appendStream("\u{1B}[2;2H")
        XCTAssertEqual(buffer.cursorPosition.row, 1)
        XCTAssertEqual(buffer.cursorPosition.column, 1)

        // Shrink terminal before restoring saved position -> must clamp safely
        buffer.setDimensions(columns: 10, rows: 5)
        buffer.appendStream("\u{1B}[u")
        XCTAssertEqual(buffer.cursorPosition.row, 4)
        XCTAssertEqual(buffer.cursorPosition.column, 9)
    }

    // MARK: - TC-VT-03: Alt-Screen ?1049h/l vs ?1047h/l vs ?47h/l Parity

    func testTC_VT_03_AlternateScreen1049_1047_47_StyleAndHistorySemantics() {
        let parser = VTParser()

        // 1. ?1049h resets current SGR style upon entering alt screen and restores saved normal style on exit
        let b1049 = TerminalRingBuffer(maxLines: 200)
        b1049.setDimensions(columns: 40, rows: 6)
        b1049.appendStream("normal-history\r\n\u{1B}[31mRED")
        b1049.appendStream("\u{1B}[?1049hALT_PLAIN")
        XCTAssertTrue(b1049.isInAlternateScreen)
        let alt1049Spans = parser.parseANSI(b1049.screenLines?.first ?? "")
        XCTAssertEqual(alt1049Spans.first?.text, "ALT_PLAIN")
        XCTAssertNil(alt1049Spans.first?.ansiColorIndex, "?1049h must reset active SGR style on alt-screen entry")

        b1049.appendStream("\u{1B}[34mBLUE_IN_ALT\u{1B}[?1049l_STILL_RED")
        XCTAssertFalse(b1049.isInAlternateScreen)
        XCTAssertEqual(plainText(of: b1049.allLines().first ?? ""), "normal-history")
        let restoredSpans = parser.parseANSI(b1049.currentActiveLine)
        XCTAssertTrue(restoredSpans.contains { $0.text.contains("_STILL_RED") && $0.ansiColorIndex == 1 },
                      "Exiting ?1049l must restore saved normal red foreground style")

        // 2. ?1047h preserves current SGR style on alt-screen entry and restores saved normal style on exit
        let b1047 = TerminalRingBuffer(maxLines: 200)
        b1047.setDimensions(columns: 40, rows: 6)
        b1047.appendStream("history-1047\r\n\u{1B}[32mGREEN")
        b1047.appendStream("\u{1B}[?1047hALT_GREEN")
        XCTAssertTrue(b1047.isInAlternateScreen)
        let alt1047Spans = parser.parseANSI(b1047.screenLines?.first ?? "")
        XCTAssertTrue(alt1047Spans.contains { $0.text.contains("ALT_GREEN") && $0.ansiColorIndex == 2 },
                      "?1047h preserves current SGR style on entry")
        b1047.appendStream("\u{1B}[35mALT_MAGENTA\u{1B}[?1047l_BACK_GREEN")
        XCTAssertFalse(b1047.isInAlternateScreen)
        XCTAssertEqual(plainText(of: b1047.allLines().first ?? ""), "history-1047")
        let restored1047 = parser.parseANSI(b1047.currentActiveLine)
        XCTAssertTrue(restored1047.contains { $0.text.contains("_BACK_GREEN") && $0.ansiColorIndex == 2 })

        // 3. ?47h/l behaves identically to ?1047h/l (preserves style on entry, restores on exit, keeps scrollback)
        let b47 = TerminalRingBuffer(maxLines: 200)
        b47.setDimensions(columns: 40, rows: 6)
        b47.appendStream("history-47\r\n\u{1B}[33mYELLOW")
        b47.appendStream("\u{1B}[?47hALT_YELLOW")
        XCTAssertTrue(b47.isInAlternateScreen)
        let alt47Spans = parser.parseANSI(b47.screenLines?.first ?? "")
        XCTAssertTrue(alt47Spans.contains { $0.text.contains("ALT_YELLOW") && $0.ansiColorIndex == 3 })
        b47.appendStream("\u{1B}[?47l_RESTORED")
        XCTAssertFalse(b47.isInAlternateScreen)
        XCTAssertEqual(plainText(of: b47.allLines().first ?? ""), "history-47")
        XCTAssertTrue(plainText(of: b47.currentActiveLine).contains("YELLOW_RESTORED"))
    }

    // MARK: - TC-VT-04: Fixed 8-Column Tab Stops & Right-Margin Clamping

    func testTC_VT_04_TabStops8ColumnExpansionAndRightMarginClamp() {
        // Normal mode: expands to spaces up to next multiple of 8, clamped at right margin
        let normal = TerminalRingBuffer(maxLines: 100)
        normal.setDimensions(columns: 20, rows: 5)
        normal.appendStream("ab\tc\t\tZ")
        // "ab" (cols 0..1) -> \t to col 8 (6 spaces) -> "c" (col 8) -> \t to col 16 (7 spaces) -> \t clamped to col 20 (4 spaces) -> "Z" wraps to next line
        let normalLines = normal.allLines().map { plainText(of: $0) }
        XCTAssertEqual(normalLines.count, 2)
        XCTAssertEqual(normalLines[0], "ab      c           ")
        XCTAssertEqual(normalLines[1], "Z")

        // Alternate screen: advances cursor to next multiple of 8 and clamps at screenColumns - 1
        let alt = TerminalRingBuffer(maxLines: 100)
        alt.setDimensions(columns: 20, rows: 5)
        alt.appendStream("\u{1B}[?1049hab\t")
        XCTAssertEqual(alt.cursorPosition.column, 8)
        alt.appendStream("X\t")
        XCTAssertEqual(alt.cursorPosition.column, 16)
        alt.appendStream("\t")
        XCTAssertEqual(alt.cursorPosition.column, 19, "Alt-screen tab must clamp at right margin (cols - 1)")
        alt.appendStream("E")
        XCTAssertEqual(plainScreenLines(of: alt)[0], "ab      X          E")
    }

    // MARK: - TC-VT-05: Erase Display (0J/1J/2J/3J) & Erase Line (0K/1K/2K) with BCE

    func testTC_VT_05_EraseDisplayAndEraseLineModesWithBCE() {
        let parser = VTParser()

        // 1. Alternate-screen EL (0K, 1K, 2K) & ED (0J, 1J, 2J, 3J) with BCE
        let alt = TerminalRingBuffer(maxLines: 100)
        alt.setDimensions(columns: 6, rows: 4)
        alt.appendStream("\u{1B}[?1049h")
        alt.appendStream("\u{1B}[1;1HAAAAAA\u{1B}[2;1HBBBBBB\u{1B}[3;1HCCCCCC\u{1B}[4;1HDDDDDD")

        // EL 0K: from col 3 to end of row 0
        alt.appendStream("\u{1B}[1;4H\u{1B}[0K")
        XCTAssertEqual(plainScreenLines(of: alt)[0], "AAA")

        // EL 1K: from start of row 1 through cursor col 2 (inclusive -> cols 0,1,2)
        alt.appendStream("\u{1B}[2;3H\u{1B}[1K")
        XCTAssertEqual(plainScreenLines(of: alt)[1], "   BBB")

        // EL 2K with BCE (bg green = 42)
        alt.appendStream("\u{1B}[42m\u{1B}[3;2H\u{1B}[2K\u{1B}[0m")
        let bceRowSpans = parser.parseANSI(alt.screenLines?[2] ?? "")
        XCTAssertTrue(bceRowSpans.contains { $0.backgroundANSIColorIndex == 2 && $0.text == "      " },
                      "EL 2K with active background color must fill erased cells with BCE spaces")

        // ED 0J from row 2 col 2 clears rest of row 2 and all of row 3
        alt.appendStream("\u{1B}[3;1HCCCCCC\u{1B}[4;1HDDDDDD")
        alt.appendStream("\u{1B}[3;3H\u{1B}[0J")
        XCTAssertEqual(plainScreenLines(of: alt)[2], "CC")
        XCTAssertEqual(plainScreenLines(of: alt)[3], "")

        // ED 1J from row 1 col 3 clears row 0 and row 1 cols 0..3
        alt.appendStream("\u{1B}[1;1HAAAAAA\u{1B}[2;1HBBBBBB")
        alt.appendStream("\u{1B}[2;4H\u{1B}[1J")
        XCTAssertEqual(plainScreenLines(of: alt)[0], "")
        XCTAssertEqual(plainScreenLines(of: alt)[1], "    BB")

        // ED 2J & 3J clear entire screen
        alt.appendStream("\u{1B}[1;1HZZZ\u{1B}[2J")
        XCTAssertTrue(plainScreenLines(of: alt).allSatisfy(\.isEmpty))
        alt.appendStream("\u{1B}[1;1HQQQ\u{1B}[3J")
        XCTAssertTrue(plainScreenLines(of: alt).allSatisfy(\.isEmpty))

        // 2. Normal-mode EL (0K/1K/2K) & ED (0J/1J/2J/3J) + BCE
        let normal = TerminalRingBuffer(maxLines: 100)
        normal.setDimensions(columns: 10, rows: 5)
        normal.appendStream("keep\r\n0123456789")
        normal.appendStream("\u{1B}[5G\u{1B}[0K") // col 4 -> keeps "0123"
        XCTAssertEqual(plainText(of: normal.currentActiveLine), "0123")

        normal.appendStream("\r\n0123456789")
        normal.appendStream("\u{1B}[3G\u{1B}[1K") // col 2 -> erases cols 0..2
        XCTAssertEqual(plainText(of: normal.currentActiveLine), "   3456789")

        normal.appendStream("\u{1B}[44m\u{1B}[2K\u{1B}[0m")
        let normalBCESpans = parser.parseANSI(normal.currentActiveLine)
        XCTAssertTrue(normalBCESpans.contains { $0.backgroundANSIColorIndex == 4 })

        // Normal ED 2J & 3J clear scrollback & set clearPending
        normal.appendStream("\u{1B}[2J")
        XCTAssertEqual(normal.committedLineCount, 0)
        XCTAssertTrue(normal.consumeClearFlag())
        normal.appendStream("hello\r\nworld\u{1B}[3J")
        XCTAssertEqual(normal.committedLineCount, 0)
        XCTAssertEqual(normal.currentActiveLine, "")
    }

    // MARK: - TC-VT-06: DECSTBM Scroll Region, IND, NEL, RI, IL, DL, SU, SD

    func testTC_VT_06_DECSTBM_ScrollRegion_IL_DL_SU_SD_IND_NEL_RI() {
        let buffer = TerminalRingBuffer(maxLines: 100)
        buffer.setDimensions(columns: 12, rows: 6)
        buffer.appendStream("\u{1B}[?1049h")
        // Populate rows 1..6 (0-based 0..5)
        buffer.appendStream("\u{1B}[1;1HROW0\u{1B}[2;1HROW1\u{1B}[3;1HROW2\u{1B}[4;1HROW3\u{1B}[5;1HROW4\u{1B}[6;1HROW5")

        // Set scroll region to rows 2..5 (0-based 1..4), preserving ROW0 (header) and ROW5 (footer)
        buffer.appendStream("\u{1B}[2;5r")
        XCTAssertEqual(buffer.cursorPosition.row, 0)
        XCTAssertEqual(buffer.cursorPosition.column, 0)

        // IND (ESC D) at bottom of scroll region (row 5 -> index 4) scrolls only rows 1..4 up
        buffer.appendStream("\u{1B}[5;3H\u{1B}D")
        var rows = plainScreenLines(of: buffer)
        XCTAssertEqual(rows[0], "ROW0", "Header above DECSTBM must remain untouched")
        XCTAssertEqual(rows[1], "ROW2")
        XCTAssertEqual(rows[2], "ROW3")
        XCTAssertEqual(rows[3], "ROW4")
        XCTAssertEqual(rows[4], "")
        XCTAssertEqual(rows[5], "ROW5", "Footer below DECSTBM must remain untouched")
        XCTAssertEqual(buffer.cursorPosition.column, 2, "IND must preserve column")

        // NEL (ESC E) moves to column 0 and scrolls down/newline
        buffer.appendStream("NEW4\u{1B}E")
        XCTAssertEqual(buffer.cursorPosition.column, 0, "NEL must reset column to 0")
        rows = plainScreenLines(of: buffer)
        XCTAssertEqual(rows[0], "ROW0")
        XCTAssertEqual(rows[5], "ROW5")

        // RI (ESC M) at scrollTop (row 2 -> index 1) inserts blank line at top of region
        buffer.appendStream("\u{1B}[2;1H\u{1B}M")
        rows = plainScreenLines(of: buffer)
        XCTAssertEqual(rows[0], "ROW0")
        XCTAssertEqual(rows[1], "", "RI at scrollTop must scroll region down")
        XCTAssertEqual(rows[2], "ROW3")
        XCTAssertEqual(rows[5], "ROW5")

        // RI (ESC M) OUTSIDE scroll region (at row 6 -> index 5) simply moves cursor up without scrolling
        buffer.appendStream("\u{1B}[6;1H\u{1B}M")
        XCTAssertEqual(buffer.cursorPosition.row, 4)
        XCTAssertEqual(plainScreenLines(of: buffer)[5], "ROW5")

        // SU (S) and SD (T) operate inside scroll region only
        buffer.appendStream("\u{1B}[2;1H\u{1B}[2KA\u{1B}[3;1H\u{1B}[2KB\u{1B}[4;1H\u{1B}[2KC\u{1B}[5;1H\u{1B}[2KD")
        buffer.appendStream("\u{1B}[1S")
        rows = plainScreenLines(of: buffer)
        XCTAssertEqual(rows[0], "ROW0")
        XCTAssertEqual(rows[1], "B")
        XCTAssertEqual(rows[4], "")
        XCTAssertEqual(rows[5], "ROW5")

        buffer.appendStream("\u{1B}[1T")
        rows = plainScreenLines(of: buffer)
        XCTAssertEqual(rows[0], "ROW0")
        XCTAssertEqual(rows[1], "")
        XCTAssertEqual(rows[2], "B")
        XCTAssertEqual(rows[5], "ROW5")

        // IL (L) and DL (M) inside scroll region
        buffer.appendStream("\u{1B}[2;1H\u{1B}[2KX1\u{1B}[3;1H\u{1B}[2KX2\u{1B}[4;1H\u{1B}[2KX3\u{1B}[5;1H\u{1B}[2KX4")
        buffer.appendStream("\u{1B}[3;1H\u{1B}[1L")
        rows = plainScreenLines(of: buffer)
        XCTAssertEqual(rows[1], "X1")
        XCTAssertEqual(rows[2], "")
        XCTAssertEqual(rows[3], "X2")
        XCTAssertEqual(rows[4], "X3")
        XCTAssertEqual(rows[5], "ROW5")

        buffer.appendStream("\u{1B}[3;1H\u{1B}[1M")
        rows = plainScreenLines(of: buffer)
        XCTAssertEqual(rows[1], "X1")
        XCTAssertEqual(rows[2], "X2")
        XCTAssertEqual(rows[3], "X3")
        XCTAssertEqual(rows[4], "")
        XCTAssertEqual(rows[5], "ROW5")
    }

    // MARK: - TC-VT-07: ICH (@), DCH (P), ECH (X) with Wide CJK Glyph Safety

    func testTC_VT_07_CharacterEdit_ICH_DCH_ECH_WideGlyphSafety() {
        // Alt-screen ICH / DCH / ECH across ASCII + CJK
        let alt = TerminalRingBuffer(maxLines: 100)
        alt.setDimensions(columns: 12, rows: 4)
        alt.appendStream("\u{1B}[?1049h")

        // ASCII: "ABCDEF" -> insert 2 at col 2 -> "AB  CDEF"
        alt.appendStream("\u{1B}[1;1HABCDEF\u{1B}[1;3H\u{1B}[2@")
        XCTAssertEqual(plainScreenLines(of: alt)[0], "AB  CDEF")

        // Delete 2 at col 2 -> "ABCDEF"
        alt.appendStream("\u{1B}[1;3H\u{1B}[2P")
        XCTAssertEqual(plainScreenLines(of: alt)[0], "ABCDEF")

        // Erase 2 at col 2 -> "AB  EF"
        alt.appendStream("\u{1B}[1;3H\u{1B}[2X")
        XCTAssertEqual(plainScreenLines(of: alt)[0], "AB  EF")

        // Wide CJK glyph safety: "中文XY" occupies cols 0-1('中'), 2-3('文'), 4('X'), 5('Y')
        // ECH 1 at col 1 (second half of '中') must normalize '中' cleanly to spaces without leaving broken half-glyph
        alt.appendStream("\u{1B}[2;1H中文XY\u{1B}[2;2H\u{1B}[1X")
        let row2 = plainScreenLines(of: alt)[1]
        XCTAssertFalse(row2.contains("中"), "Half-erased wide CJK glyph must be cleared cleanly")
        XCTAssertTrue(row2.contains("文XY"), "Adjacent intact wide glyph and ASCII tail must survive: \(row2)")

        // Normal-mode ICH / DCH / ECH
        let normal = TerminalRingBuffer(maxLines: 100)
        normal.setDimensions(columns: 12, rows: 4)
        normal.appendStream("hello")
        normal.appendStream("\u{1B}[3G\u{1B}[2@")
        XCTAssertEqual(plainText(of: normal.currentActiveLine), "he  llo")
        normal.appendStream("\u{1B}[3G\u{1B}[2P")
        XCTAssertEqual(plainText(of: normal.currentActiveLine), "hello")
        normal.appendStream("\u{1B}[2G\u{1B}[2X")
        XCTAssertEqual(plainText(of: normal.currentActiveLine), "h  lo")
    }

    // MARK: - TC-VT-08: Mouse Tracking Full Matrix (1000/1002/1003, SGR 1006, Legacy X10, Middle, Modifiers, Bypass)

    @MainActor
    func testTC_VT_08_MouseTracking1000_1002_1003_SGR1006_And_LegacyX10() throws {
        let terminal = NativeTerminalView(frame: NSRect(x: 0, y: 0, width: 2400, height: 1200), textContainer: nil)
        let buffer = TerminalRingBuffer()
        buffer.setDimensions(columns: 260, rows: 260)
        terminal.ringBuffer = buffer

        var recordedChunks: [Data] = []
        terminal.onInput = { recordedChunks.append($0) }
        let originLoc = terminal.convert(NSPoint(x: 11, y: 11), to: nil)

        // 1. Mode 1000 + SGR 1006: press & release emitted, drags suppressed
        buffer.appendStream("\u{1B}[?1000;1006h")
        let leftDown = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: originLoc, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let leftDrag = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDragged, location: originLoc, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let leftUp = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseUp, location: originLoc, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
        terminal.mouseDown(with: leftDown)
        terminal.mouseDragged(with: leftDrag)
        terminal.mouseUp(with: leftUp)
        let mode1000Str = recordedChunks.map { String(decoding: $0, as: UTF8.self) }.joined()
        XCTAssertEqual(mode1000Str, "\u{1B}[<0;1;1M\u{1B}[<0;1;1m", "Mode 1000 must suppress drag reports")

        // 2. Mode 1002 + SGR 1006: Option (+8) & Control (+16) modifiers + middle button (1/33)
        recordedChunks.removeAll()
        buffer.appendStream("\u{1B}[?1002;1006h")
        let optCtrlDown = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: originLoc, modifierFlags: [.option, .control], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        terminal.mouseDown(with: optCtrlDown)
        XCTAssertEqual(String(decoding: recordedChunks.last ?? Data(), as: UTF8.self), "\u{1B}[<24;1;1M")

        if let midDown = makeMiddleMouseEvent(type: .otherMouseDown, location: originLoc),
           let midDrag = makeMiddleMouseEvent(type: .otherMouseDragged, location: originLoc),
           let midUp = makeMiddleMouseEvent(type: .otherMouseUp, location: originLoc) {
            recordedChunks.removeAll()
            terminal.otherMouseDown(with: midDown)
            terminal.otherMouseDragged(with: midDrag)
            terminal.otherMouseUp(with: midUp)
            let midEvents = recordedChunks.map { String(decoding: $0, as: UTF8.self) }
            XCTAssertEqual(midEvents.count, 3)
            XCTAssertTrue(midEvents[0].hasPrefix("\u{1B}[<1;") && midEvents[0].hasSuffix("M"), "Middle down must emit SGR button 1 M, got: \(midEvents[0].debugDescription)")
            XCTAssertTrue(midEvents[1].hasPrefix("\u{1B}[<33;") && midEvents[1].hasSuffix("M"), "Middle drag must emit SGR button 33 M, got: \(midEvents[1].debugDescription)")
            XCTAssertTrue(midEvents[2].hasPrefix("\u{1B}[<1;") && midEvents[2].hasSuffix("m"), "Middle up must emit SGR button 1 m, got: \(midEvents[2].debugDescription)")
        }

        // 3. Mode 1003 + SGR 1006: any-event motion emits button 35
        recordedChunks.removeAll()
        buffer.appendStream("\u{1B}[?1003;1006h")
        let hover = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: originLoc, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
        terminal.mouseMoved(with: hover)
        XCTAssertEqual(String(decoding: recordedChunks.last ?? Data(), as: UTF8.self), "\u{1B}[<35;1;1M")

        // 4. Shift and Command bypass remote mouse reporting to restore local selection
        recordedChunks.removeAll()
        let shiftDown = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: originLoc, modifierFlags: [.shift], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let cmdDown = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: originLoc, modifierFlags: [.command], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        terminal.mouseDown(with: shiftDown)
        terminal.mouseDown(with: cmdDown)
        XCTAssertTrue(recordedChunks.isEmpty, "Shift/Command must bypass mouse tracking for local selection")

        // 5. Legacy X10 binary encoding (\x1B[M<cb><cx><cy>) + coordinate clamping at 223 (byte 255)
        recordedChunks.removeAll()
        buffer.appendStream("\u{1B}[?1006l\u{1B}[?1000h")
        XCTAssertFalse(buffer.isSGRMouseEnabled)
        XCTAssertEqual(buffer.mouseTrackingMode, 1000)

        let farLoc = terminal.convert(NSPoint(x: 99_999, y: 99_999), to: nil)
        let x10Down = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: farLoc, modifierFlags: [.option], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let x10Up = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseUp, location: farLoc, modifierFlags: [.option], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
        terminal.mouseDown(with: x10Down)
        terminal.mouseUp(with: x10Up)

        XCTAssertEqual(recordedChunks.count, 2)
        // Down: ESC [ M (0+8+32=40) (223+32=255) (223+32=255)
        XCTAssertEqual(Array(recordedChunks[0]), [0x1B, 0x5B, 0x4D, 40, 255, 255])
        // Release: ESC [ M (3+8+32=43) 255 255
        XCTAssertEqual(Array(recordedChunks[1]), [0x1B, 0x5B, 0x4D, 43, 255, 255])
    }

    // MARK: - TC-VT-09: SGR Complete Attribute Toggle Matrix & Colon Subparameters

    func testTC_VT_09_SGRCompleteAttributeToggleAndColonSubparameters() {
        var style = SGRStyle(foreground: nil, index: nil, bold: false)

        // Enable all visual attributes 1/2/3/4/7/9 + bright fg 91 & bright bg 104
        style.apply(param: "1;2;3;4;7;9;91;104")
        XCTAssertTrue(style.bold)
        XCTAssertTrue(style.dim)
        XCTAssertTrue(style.italic)
        XCTAssertTrue(style.underline)
        XCTAssertTrue(style.inverse)
        XCTAssertTrue(style.strikethrough)
        XCTAssertEqual(style.index, 9)
        XCTAssertEqual(style.backgroundIndex, 12)

        // Individual resets: 22 clears bold+dim; 23 italic; 24 underline; 27 inverse; 29 strikethrough; 39 fg; 49 bg
        style.apply(param: "22")
        XCTAssertFalse(style.bold)
        XCTAssertFalse(style.dim)
        XCTAssertTrue(style.italic)

        style.apply(param: "23;24;27;29;39;49")
        XCTAssertFalse(style.italic)
        XCTAssertFalse(style.underline)
        XCTAssertFalse(style.inverse)
        XCTAssertFalse(style.strikethrough)
        XCTAssertNil(style.foreground)
        XCTAssertNil(style.index)
        XCTAssertNil(style.background)
        XCTAssertNil(style.backgroundIndex)

        // Colon subparameters: 4:3 enables underline, 4:0 disables underline, 38:2:CS:R:G:B truecolor, RGB > 255 clamped
        style.apply(param: "4:3;38:2:0:300:128:15;48:5:196")
        XCTAssertTrue(style.underline)
        XCTAssertEqual(style.foreground, "#FF800F", "Out-of-range RGB > 255 must clamp to 255")
        XCTAssertNotNil(style.background)

        style.apply(param: "4:0")
        XCTAssertFalse(style.underline, "Colon SGR 4:0 must disable underline")

        // Private CSI prefix (>4;2m) must NOT mutate SGR style
        let snapshot = style
        style.apply(param: ">4;2")
        XCTAssertEqual(style, snapshot, "Private prefix parameters like >4;2 must be rejected by SGRStyle")

        // Verify through TerminalRingBuffer that CSI >4;2m does not corrupt SGR attributes
        let buffer = TerminalRingBuffer(maxLines: 50)
        buffer.appendStream("\u{1B}[1;32m\u{1B}[>4;2mOK")
        let spans = VTParser().parseANSI(buffer.currentActiveLine)
        XCTAssertTrue(spans.contains { $0.text == "OK" && $0.isBold && $0.ansiColorIndex == 2 })
    }

    // MARK: - TC-VT-10: OSC 0/2/7/8/9/52/133/777 BEL & ST Fragmented Byte-by-Byte

    func testTC_VT_10_OSC0_2_7_8_9_52_133_777_BELAndSTFragmentedByteByByte() {
        // 1. DirectoryChangeStreamParser across 1-byte chunks for OSC 0, 2, 7, 1337 with BEL and ST
        let dirPayload =
            "pre" +
            "\u{1B}]0;ops@host: /var/log/中文 dir\u{07}" +
            "\u{1B}]2;root@box:/etc/nginx\u{1B}\\" +
            "\u{1B}]7;file://box/srv/app%20one\u{07}" +
            "\u{1B}]1337;CurrentDir=/opt/aether\u{1B}\\" +
            "post"
        var dirParser = DirectoryChangeStreamParser()
        var dirText = ""
        var dirPaths: [String] = []
        for byte in dirPayload.utf8 {
            let chunk = dirParser.consume(Data([byte]))
            dirText.append(chunk.text)
            dirPaths.append(contentsOf: chunk.paths)
        }
        XCTAssertEqual(dirText, "prepost")
        XCTAssertEqual(dirPaths, ["/var/log/中文 dir", "/etc/nginx", "/srv/app one", "/opt/aether"])

        // 2. TerminalRingBuffer 1-byte feed for OSC 8, 9, 9;4 (ignored), 52 (write + ? rejected), 133, 777
        let buffer = TerminalRingBuffer(maxLines: 100)
        final class CallbackCollector: @unchecked Sendable {
            private let lock = NSLock()
            private var _osc52s: [OSC52WriteRequest] = []
            private var _notes: [(String?, String)] = []
            func appendOSC52(_ req: OSC52WriteRequest) { lock.withLock { _osc52s.append(req) } }
            func appendNote(_ t: String?, _ b: String) { lock.withLock { _notes.append((t, b)) } }
            var osc52s: [OSC52WriteRequest] { lock.withLock { _osc52s } }
            var notes: [(String?, String)] { lock.withLock { _notes } }
        }
        let collector = CallbackCollector()
        buffer.onOSC52WriteRequest = { req in collector.appendOSC52(req) }
        buffer.onDesktopNotification = { t, b in collector.appendNote(t, b) }

        let encodedClip = Data("hello clip".utf8).base64EncodedString()
        let stream =
            "\u{1B}]133;A\u{07}prompt$ \u{1B}]133;B\u{07}echo hi\u{1B}]133;C\u{07}\r\n" +
            "\u{1B}]8;;https://example.test/docs\u{1B}\\DOCS\u{1B}]8;;\u{1B}\\\r\n" +
            "\u{1B}]9;Build Finished\u{07}" +
            "\u{1B}]9;4;1;50\u{07}" +
            "\u{1B}]777;notify;Deploy;v1.36 live\u{1B}\\" +
            "\u{1B}]52;c;\(encodedClip)\u{07}" +
            "\u{1B}]52;c;?\u{07}" +
            "\u{1B}]133;D;0\u{07}"

        for byte in stream.utf8 {
            buffer.appendData(Data([byte]))
        }
        buffer.finishStream()

        let osc52s = collector.osc52s
        let notes = collector.notes
        XCTAssertEqual(osc52s.count, 1, "OSC 52 read query (?) must be rejected while valid write succeeds")
        XCTAssertEqual(osc52s.first?.text, "hello clip")
        XCTAssertEqual(notes.count, 2, "OSC 9;4 progress subcommand must be ignored")
        XCTAssertEqual(notes[0].1, "Build Finished")
        XCTAssertEqual(notes[1].0, "Deploy")
        XCTAssertEqual(notes[1].1, "v1.36 live")
        XCTAssertEqual(buffer.shellIntegration.lastCompletedRecord?.exitCode, 0)
        let linkSpans = VTParser().parseANSI(buffer.allLines().joined(separator: "\n"))
        XCTAssertTrue(linkSpans.contains { $0.text == "DOCS" && $0.linkURI == "https://example.test/docs" })
    }

    // MARK: - TC-VT-11: DCS/PM/APC/SOS Isolation, 3-Byte Charset Fragmentation & Oversized Recovery

    func testTC_VT_11_ControlStringIsolation_DCS_PM_APC_SOS_CharsetAndOversizedRecovery() {
        let buffer = TerminalRingBuffer(maxLines: 100)
        let controls =
            "A" +
            "\u{1B}P+q544e\u{1B}\\" +       // DCS
            "B" +
            "\u{1B}^private-msg\u{1B}\\" +  // PM
            "C" +
            "\u{1B}_app-cmd\u{1B}\\" +      // APC
            "D" +
            "\u{1B}Xsos-payload\u{1B}\\" +  // SOS
            "E" +
            "\u{1B}(B\u{1B})0" +            // 3-byte charset designations
            "F\r\n"

        // Feed byte-by-byte to stress every fragmentation boundary
        for byte in controls.utf8 {
            buffer.appendData(Data([byte]))
        }
        buffer.finishStream()
        XCTAssertEqual(buffer.allLines().map { plainText(of: $0) }, ["ABCDEF"])

        // Oversized unclosed OSC (>160KB) must drop safely and recover on newline
        let hugeOSC = "\u{1B}]0;" + String(repeating: "x", count: TerminalRingBuffer.maxUnclosedOSCChars + 64) + "\nRECOVERED_OSC\r\n"
        buffer.appendStream(hugeOSC)
        XCTAssertTrue(buffer.allLines().map { plainText(of: $0) }.contains("RECOVERED_OSC"))
        XCTAssertFalse(buffer.allLines().joined().contains("xxxxxxxxxx"), "Oversized unclosed OSC must not leak into visible text")

        // Oversized unclosed DCS (>160KB) must drop safely and recover on newline
        let hugeDCS = "\u{1B}P" + String(repeating: "y", count: TerminalRingBuffer.maxUnclosedOSCChars + 64) + "\nRECOVERED_DCS\r\n"
        buffer.appendStream(hugeDCS)
        XCTAssertTrue(buffer.allLines().map { plainText(of: $0) }.contains("RECOVERED_DCS"))
        XCTAssertFalse(buffer.allLines().joined().contains("yyyyyyyyyy"), "Oversized unclosed DCS must not leak into visible text")
    }

    // MARK: - TC-VT-12: exportTranscript(includeANSI:) Soft-Wrap Rejoin, Hard Newlines & Alt-Screen

    func testTC_VT_12_ExportTranscriptPlainAndANSIWithSoftWrapRejoin() {
        let buffer = TerminalRingBuffer(maxLines: 100)
        buffer.setDimensions(columns: 10, rows: 6)

        // Write a 16-char colored line (soft-wraps at col 10) followed by a hard newline and second line
        buffer.appendStream("\u{1B}[32mABCDEFGHIJKLMNOP\u{1B}[0m\r\nsecond-line")

        let plain = buffer.exportTranscript(includeANSI: false)
        XCTAssertEqual(plain, "ABCDEFGHIJKLMNOP\nsecond-line", "Plain export must rejoin soft-wrapped lines and strip ANSI")
        XCTAssertFalse(plain.contains("\u{1B}["), "Plain transcript must contain zero ANSI escape codes")

        let rawANSI = buffer.exportTranscript(includeANSI: true)
        XCTAssertTrue(rawANSI.contains("\u{1B}["), "ANSI export must retain SGR escape sequences")
        XCTAssertEqual(plainText(of: rawANSI), "ABCDEFGHIJKLMNOP\nsecond-line")

        // Alt-screen export trims trailing empty rows
        buffer.appendStream("\u{1B}[?1049h\u{1B}[1;1H\u{1B}[36mHEADER\u{1B}[0m\u{1B}[2;1HBODY")
        let altPlain = buffer.exportTranscript(includeANSI: false)
        XCTAssertEqual(altPlain, "HEADER\nBODY")
        let altANSI = buffer.exportTranscript(includeANSI: true)
        XCTAssertTrue(altANSI.contains("\u{1B}["))
        XCTAssertEqual(plainText(of: altANSI), "HEADER\nBODY")
    }
}
