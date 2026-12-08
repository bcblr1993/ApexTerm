import XCTest
import os
@testable import ApexTerminal

final class V33KittyAndTUITests: XCTestCase {

    private func asciiCode(_ scalar: UnicodeScalar) -> UInt32 {
        scalar.value
    }

    // MARK: - 1. Kitty Flags Bitmask & Stack Push/Pop/Set/Query

    func testKittyFlagsBitmaskClampingAndStackLifecycle() {
        let clamped = KittyKeyboardFlags(clamping: 0xFF)
        XCTAssertEqual(clamped, KittyKeyboardFlags.allSupported)
        XCTAssertEqual(clamped.rawValue, 31)

        var state = KittyKeyboardState(maxStackDepth: 4)
        XCTAssertEqual(state.flags, [])
        XCTAssertEqual(state.stackDepth, 0)
        XCTAssertEqual(state.queryResponse(), "\u{1B}[?0u")

        // Push up to and beyond bounded stack capacity (oldest dropped when full)
        state.push(.disambiguate) // stack: [0], current: 1
        state.push([.disambiguate, .reportEvents]) // stack: [0, 1], current: 3
        state.push([.disambiguate, .reportAllKeys]) // stack: [0, 1, 3], current: 9
        state.push([.reportText]) // stack: [0, 1, 3, 9], current: 16
        state.push(.allSupported) // stack drops 0 -> [1, 3, 9, 16], current: 31
        XCTAssertEqual(state.stackDepth, 4)
        XCTAssertEqual(state.flags, .allSupported)

        state.pop(count: 1)
        XCTAssertEqual(state.flags, [.reportText])
        state.pop(count: 2)
        XCTAssertEqual(state.flags, [.disambiguate, .reportEvents])
        state.pop(count: 10)
        XCTAssertEqual(state.flags, [])
        XCTAssertEqual(state.stackDepth, 0)
    }

    func testRingBufferKittyCSISequencesAndFragmentedPackets() {
        let buffer = TerminalRingBuffer(maxLines: 50)
        let responses = OSAllocatedUnfairLock<[String]>(initialState: [])
        buffer.onTerminalQueryResponse = { response in
            responses.withLock { $0.append(response) }
        }

        // Initial query
        buffer.appendStream("\u{1B}[?u")
        XCTAssertEqual(buffer.kittyKeyboardFlags, [])

        // Push 1, push 3, query
        buffer.appendStream("\u{1B}[>1u\u{1B}[>3u\u{1B}[?u")
        XCTAssertEqual(buffer.kittyKeyboardFlags, [.disambiguate, .reportEvents])
        XCTAssertEqual(buffer.kittyKeyboardStackDepth, 2)

        // Set mode 2 (OR bit 4 -> 7), mode 3 (clear bit 2 -> 5), mode 1 (replace -> 9) without changing stack depth
        buffer.appendStream("\u{1B}[=4;2u")
        XCTAssertEqual(buffer.kittyKeyboardFlags.rawValue, 7)
        XCTAssertEqual(buffer.kittyKeyboardStackDepth, 2)

        buffer.appendStream("\u{1B}[=2;3u")
        XCTAssertEqual(buffer.kittyKeyboardFlags.rawValue, 5)

        buffer.appendStream("\u{1B}[=9u\u{1B}[?u")
        XCTAssertEqual(buffer.kittyKeyboardFlags.rawValue, 9)
        XCTAssertEqual(buffer.kittyKeyboardStackDepth, 2)

        // Pop 1 -> restores 1; pop omitted count -> restores 0
        buffer.appendStream("\u{1B}[<1u")
        XCTAssertEqual(buffer.kittyKeyboardFlags, [.disambiguate])
        buffer.appendStream("\u{1B}[<u")
        XCTAssertEqual(buffer.kittyKeyboardFlags, [])
        XCTAssertEqual(buffer.kittyKeyboardStackDepth, 0)

        // Fragmented push + query across chunks
        buffer.appendStream("\u{1B}[>5")
        buffer.appendStream("u\u{1B}[?")
        buffer.appendStream("u")
        XCTAssertEqual(buffer.kittyKeyboardFlags.rawValue, 5)

        // Omitted push (`\e[>u` pushes current and sets 0) & omitted set (`\e[=u` sets 0)
        buffer.appendStream("\u{1B}[>u")
        XCTAssertEqual(buffer.kittyKeyboardFlags, [])
        XCTAssertEqual(buffer.kittyKeyboardStackDepth, 2)
        buffer.appendStream("\u{1B}[<u")
        XCTAssertEqual(buffer.kittyKeyboardFlags.rawValue, 5)
        buffer.appendStream("\u{1B}[=u")
        XCTAssertEqual(buffer.kittyKeyboardFlags, [])

        XCTAssertEqual(
            responses.withLock { $0 },
            ["\u{1B}[?0u", "\u{1B}[?3u", "\u{1B}[?9u", "\u{1B}[?5u"]
        )
        // None of the Kitty CSI sequences should leak visible characters into the buffer
        XCTAssertTrue(buffer.allLines().isEmpty)
    }

    // MARK: - 2. Primary vs Alternate Screen Stack Isolation & RIS Reset

    func testPrimaryAndAlternateScreenStacksAreIsolatedAndResetOnRIS() {
        let buffer = TerminalRingBuffer(maxLines: 50)
        let responses = OSAllocatedUnfairLock<[String]>(initialState: [])
        buffer.onTerminalQueryResponse = { resp in
            responses.withLock { $0.append(resp) }
        }

        // Primary screen pushes 1 then 5
        buffer.appendStream("\u{1B}[>1u\u{1B}[>5u\u{1B}[?u")
        XCTAssertFalse(buffer.isInAlternateScreen)
        XCTAssertEqual(buffer.kittyKeyboardFlags.rawValue, 5)
        XCTAssertEqual(buffer.kittyKeyboardStackDepth, 2)

        // Enter alternate screen (?1049h): alternate screen starts clean with flags == 0
        buffer.appendStream("\u{1B}[?1049h\u{1B}[?u")
        XCTAssertTrue(buffer.isInAlternateScreen)
        XCTAssertEqual(buffer.kittyKeyboardFlags, [])
        XCTAssertEqual(buffer.kittyKeyboardStackDepth, 0)

        // Alternate screen pushes 11 and ORs 4 -> 15
        buffer.appendStream("\u{1B}[>11u\u{1B}[=4;2u\u{1B}[?u")
        XCTAssertEqual(buffer.kittyKeyboardFlags.rawValue, 15)
        XCTAssertEqual(buffer.kittyKeyboardStackDepth, 1)

        // Exit alternate screen (?1049l): primary screen stack & flags are intact
        buffer.appendStream("\u{1B}[?1049l\u{1B}[?u")
        XCTAssertFalse(buffer.isInAlternateScreen)
        XCTAssertEqual(buffer.kittyKeyboardFlags.rawValue, 5)
        XCTAssertEqual(buffer.kittyKeyboardStackDepth, 2)

        // Re-enter alternate screen (?47h): alternate screen stack was preserved separately
        buffer.appendStream("\u{1B}[?47h\u{1B}[?u")
        XCTAssertTrue(buffer.isInAlternateScreen)
        XCTAssertEqual(buffer.kittyKeyboardFlags.rawValue, 15)
        XCTAssertEqual(buffer.kittyKeyboardStackDepth, 1)

        // Enable modifyOtherKeys mode 2, then send RIS (`\ec`) -> resets primary, alternate, and modifyOtherKeys
        buffer.appendStream("\u{1B}[>4;2m")
        XCTAssertEqual(buffer.modifyOtherKeysMode, .allModified)

        buffer.appendStream("\u{1B}c")
        XCTAssertFalse(buffer.isInAlternateScreen)
        XCTAssertEqual(buffer.kittyKeyboardFlags, [])
        XCTAssertEqual(buffer.kittyKeyboardStackDepth, 0)
        XCTAssertEqual(buffer.modifyOtherKeysMode, .disabled)

        // Entering alternate screen after RIS confirms alternate stack was also cleared
        buffer.appendStream("\u{1B}[?1049h\u{1B}[?u")
        XCTAssertEqual(buffer.kittyKeyboardFlags, [])
        XCTAssertEqual(buffer.kittyKeyboardStackDepth, 0)

        XCTAssertEqual(
            responses.withLock { $0 },
            ["\u{1B}[?5u", "\u{1B}[?0u", "\u{1B}[?15u", "\u{1B}[?5u", "\u{1B}[?15u", "\u{1B}[?0u"]
        )
    }

    // MARK: - 3. Kitty CSI u Encoding & Legacy Fallback

    func testKittyDisambiguateEncodingForShiftEnterCtrlICtrlMEscapeTabBackspaceArrowsAndFunctionKeys() {
        let flags: KittyKeyboardFlags = [.disambiguate]

        // Shift+Enter -> \e[13;2u
        XCTAssertEqual(
            KittyKeyboardEncoder.encode(KittyKeyInput(key: .enter, modifiers: .shift), flags: flags),
            "\u{1B}[13;2u"
        )
        // Ctrl+I -> \e[105;5u (even if uppercase 'I' scalar is passed)
        XCTAssertEqual(
            KittyKeyboardEncoder.encode(KittyKeyInput(key: .unicode(asciiCode("i")), modifiers: .control), flags: flags),
            "\u{1B}[105;5u"
        )
        XCTAssertEqual(
            KittyKeyboardEncoder.encode(KittyKeyInput(key: .unicode(asciiCode("I")), modifiers: [.control, .shift]), flags: flags),
            "\u{1B}[105;6u"
        )
        // Ctrl+M -> \e[109;5u
        XCTAssertEqual(
            KittyKeyboardEncoder.encode(KittyKeyInput(key: .unicode(asciiCode("m")), modifiers: .control), flags: flags),
            "\u{1B}[109;5u"
        )
        // Escape -> \e[27u, Shift+Escape -> \e[27;2u
        XCTAssertEqual(
            KittyKeyboardEncoder.encode(KittyKeyInput(key: .escape), flags: flags),
            "\u{1B}[27u"
        )
        XCTAssertEqual(
            KittyKeyboardEncoder.encode(KittyKeyInput(key: .escape, modifiers: .shift), flags: flags),
            "\u{1B}[27;2u"
        )
        // Tab / Shift+Tab / Ctrl+Tab
        XCTAssertEqual(KittyKeyboardEncoder.encode(KittyKeyInput(key: .tab), flags: flags), "\t")
        XCTAssertEqual(KittyKeyboardEncoder.encode(KittyKeyInput(key: .tab, modifiers: .shift), flags: flags), "\u{1B}[9;2u")
        XCTAssertEqual(KittyKeyboardEncoder.encode(KittyKeyInput(key: .tab, modifiers: .control), flags: flags), "\u{1B}[9;5u")
        // Backspace / Ctrl+Backspace / Option+Backspace
        XCTAssertEqual(KittyKeyboardEncoder.encode(KittyKeyInput(key: .backspace), flags: flags), "\u{7F}")
        XCTAssertEqual(KittyKeyboardEncoder.encode(KittyKeyInput(key: .backspace, modifiers: .control), flags: flags), "\u{1B}[127;5u")
        XCTAssertEqual(KittyKeyboardEncoder.encode(KittyKeyInput(key: .backspace, modifiers: .alt), flags: flags), "\u{1B}[127;3u")
        // Printable ASCII with vs without non-shift modifiers
        XCTAssertEqual(KittyKeyboardEncoder.encode(KittyKeyInput(key: .unicode(asciiCode("a"))), flags: flags), "a")
        XCTAssertEqual(KittyKeyboardEncoder.encode(KittyKeyInput(key: .unicode(asciiCode("a")), modifiers: .shift), flags: flags), "A")
        XCTAssertEqual(KittyKeyboardEncoder.encode(KittyKeyInput(key: .unicode(asciiCode("c")), modifiers: .control), flags: flags), "\u{1B}[99;5u")
        XCTAssertEqual(KittyKeyboardEncoder.encode(KittyKeyInput(key: .unicode(asciiCode("x")), modifiers: .alt), flags: flags), "\u{1B}[120;3u")
        // Arrows, Home/End, Delete/PageUp, Function keys with modifiers
        XCTAssertEqual(KittyKeyboardEncoder.encode(KittyKeyInput(key: .up), flags: flags), "\u{1B}[A")
        XCTAssertEqual(KittyKeyboardEncoder.encode(KittyKeyInput(key: .up, modifiers: .shift), flags: flags), "\u{1B}[1;2A")
        XCTAssertEqual(KittyKeyboardEncoder.encode(KittyKeyInput(key: .home, modifiers: .control), flags: flags), "\u{1B}[1;5H")
        XCTAssertEqual(KittyKeyboardEncoder.encode(KittyKeyInput(key: .delete, modifiers: .control), flags: flags), "\u{1B}[3;5~")
        XCTAssertEqual(KittyKeyboardEncoder.encode(KittyKeyInput(key: .f1), flags: flags), "\u{1B}OP")
        XCTAssertEqual(KittyKeyboardEncoder.encode(KittyKeyInput(key: .f1, modifiers: .control), flags: flags), "\u{1B}[1;5P")
        XCTAssertEqual(KittyKeyboardEncoder.encode(KittyKeyInput(key: .f5, modifiers: .alt), flags: flags), "\u{1B}[15;3~")
        // Release events suppressed without .reportEvents
        XCTAssertNil(KittyKeyboardEncoder.encode(KittyKeyInput(key: .enter, eventType: .release), flags: flags))
    }

    func testKittyReportEventsReportAlternatesReportAllKeysAndReportText() {
        let allFlags: KittyKeyboardFlags = [.disambiguate, .reportEvents, .reportAlternates, .reportAllKeys, .reportText]

        // Press / repeat / release of 'a' with reportAllKeys + reportEvents + reportText
        XCTAssertEqual(
            KittyKeyboardEncoder.encode(
                KittyKeyInput(key: .unicode(asciiCode("a")), eventType: .press, associatedText: "a"),
                flags: allFlags
            ),
            "\u{1B}[97;1;97u"
        )
        XCTAssertEqual(
            KittyKeyboardEncoder.encode(
                KittyKeyInput(key: .unicode(asciiCode("a")), eventType: .repeat, associatedText: "a"),
                flags: allFlags
            ),
            "\u{1B}[97;1:2;97u"
        )
        XCTAssertEqual(
            KittyKeyboardEncoder.encode(
                KittyKeyInput(key: .unicode(asciiCode("a")), eventType: .release, associatedText: "a"),
                flags: allFlags
            ),
            "\u{1B}[97;1:3u"
        )

        // Shifted alternate + base layout + text
        XCTAssertEqual(
            KittyKeyboardEncoder.encode(
                KittyKeyInput(
                    key: .unicode(asciiCode("a")),
                    modifiers: .shift,
                    eventType: .press,
                    shiftedKey: asciiCode("A"),
                    associatedText: "A"
                ),
                flags: allFlags
            ),
            "\u{1B}[97:65;2;65u"
        )

        // Unmodified Enter / Tab / Backspace under reportAllKeys (without reportText)
        let allKeysOnly: KittyKeyboardFlags = [.disambiguate, .reportAllKeys]
        XCTAssertEqual(KittyKeyboardEncoder.encode(KittyKeyInput(key: .enter), flags: allKeysOnly), "\u{1B}[13u")
        XCTAssertEqual(KittyKeyboardEncoder.encode(KittyKeyInput(key: .tab), flags: allKeysOnly), "\u{1B}[9u")
        XCTAssertEqual(KittyKeyboardEncoder.encode(KittyKeyInput(key: .backspace), flags: allKeysOnly), "\u{1B}[127u")
    }

    func testLegacyFallbackWhenKittyFlagsAreZero() {
        let legacy: KittyKeyboardFlags = []
        XCTAssertEqual(KittyKeyboardEncoder.encode(KittyKeyInput(key: .enter, modifiers: .shift), flags: legacy), "\r")
        XCTAssertEqual(KittyKeyboardEncoder.encode(KittyKeyInput(key: .unicode(asciiCode("i")), modifiers: .control), flags: legacy), "\t")
        XCTAssertEqual(KittyKeyboardEncoder.encode(KittyKeyInput(key: .unicode(asciiCode("m")), modifiers: .control), flags: legacy), "\r")
        XCTAssertEqual(KittyKeyboardEncoder.encode(KittyKeyInput(key: .unicode(asciiCode("c")), modifiers: .control), flags: legacy), "\u{03}")
        XCTAssertEqual(KittyKeyboardEncoder.encode(KittyKeyInput(key: .escape), flags: legacy), "\u{1B}")
        XCTAssertEqual(KittyKeyboardEncoder.encode(KittyKeyInput(key: .tab, modifiers: .shift), flags: legacy), "\u{1B}[Z")
        XCTAssertEqual(KittyKeyboardEncoder.encode(KittyKeyInput(key: .backspace, modifiers: .alt), flags: legacy), "\u{1B}\u{7F}")
        XCTAssertEqual(KittyKeyboardEncoder.encode(KittyKeyInput(key: .up), flags: legacy, applicationCursorKeys: false), "\u{1B}[A")
        XCTAssertEqual(KittyKeyboardEncoder.encode(KittyKeyInput(key: .up), flags: legacy, applicationCursorKeys: true), "\u{1B}OA")
        XCTAssertEqual(KittyKeyboardEncoder.encode(KittyKeyInput(key: .f1), flags: legacy), "\u{1B}OP")
        XCTAssertEqual(KittyKey.fromMacKeyCode(36), .enter)
        XCTAssertEqual(KittyKey.fromMacKeyCode(53), .escape)
        XCTAssertEqual(KittyKey.fromMacKeyCode(126), .up)
        XCTAssertEqual(KittyKey.fromMacKeyCode(122), .f1)
    }

    // MARK: - 4. modifyOtherKeys Mode 1 & Mode 2 + Kitty Precedence

    func testModifyOtherKeysModesAndKittyPrecedenceInRingBuffer() {
        let buffer = TerminalRingBuffer(maxLines: 50)
        let responses = OSAllocatedUnfairLock<[String]>(initialState: [])
        buffer.onTerminalQueryResponse = { resp in responses.withLock { $0.append(resp) } }

        // Mode 1 (exceptStandard)
        buffer.appendStream("\u{1B}[>4;1m\u{1B}[?4m")
        XCTAssertEqual(buffer.modifyOtherKeysMode, .exceptStandard)
        XCTAssertEqual(buffer.encodeKittyKey(KittyKeyInput(key: .enter, modifiers: .shift)), "\u{1B}[27;2;13~")
        XCTAssertEqual(buffer.encodeKittyKey(KittyKeyInput(key: .unicode(asciiCode("1")), modifiers: .control)), "\u{1B}[27;5;49~")
        XCTAssertEqual(buffer.encodeKittyKey(KittyKeyInput(key: .unicode(asciiCode("i")), modifiers: .control)), "\t")
        XCTAssertEqual(buffer.encodeKittyKey(KittyKeyInput(key: .unicode(asciiCode("m")), modifiers: .control)), "\r")

        // Mode 2 (allModified)
        buffer.appendStream("\u{1B}[>4;2m\u{1B}[?4m")
        XCTAssertEqual(buffer.modifyOtherKeysMode, .allModified)
        XCTAssertEqual(buffer.encodeKittyKey(KittyKeyInput(key: .enter, modifiers: .shift)), "\u{1B}[27;2;13~")
        XCTAssertEqual(buffer.encodeKittyKey(KittyKeyInput(key: .unicode(asciiCode("i")), modifiers: .control)), "\u{1B}[27;5;105~")
        XCTAssertEqual(buffer.encodeKittyKey(KittyKeyInput(key: .unicode(asciiCode("m")), modifiers: .control)), "\u{1B}[27;5;109~")
        XCTAssertEqual(buffer.encodeKittyKey(KittyKeyInput(key: .unicode(asciiCode(" ")), modifiers: .shift)), "\u{1B}[27;2;32~")
        // Plain Shift+letter still produces uppercase letter
        XCTAssertEqual(buffer.encodeKittyKey(KittyKeyInput(key: .unicode(asciiCode("a")), modifiers: .shift)), "A")

        // Kitty flags take precedence over modifyOtherKeys; popping restores modifyOtherKeys
        buffer.appendStream("\u{1B}[>1u")
        XCTAssertEqual(buffer.encodeKittyKey(KittyKeyInput(key: .enter, modifiers: .shift)), "\u{1B}[13;2u")
        XCTAssertEqual(buffer.encodeKittyKey(KittyKeyInput(key: .unicode(asciiCode("i")), modifiers: .control)), "\u{1B}[105;5u")

        buffer.appendStream("\u{1B}[<u")
        XCTAssertEqual(buffer.encodeKittyKey(KittyKeyInput(key: .enter, modifiers: .shift)), "\u{1B}[27;2;13~")

        // Disable via >4m (omitted N defaults to 0)
        buffer.appendStream("\u{1B}[>4m\u{1B}[?4m")
        XCTAssertEqual(buffer.modifyOtherKeysMode, .disabled)
        XCTAssertEqual(buffer.encodeKittyKey(KittyKeyInput(key: .enter, modifiers: .shift)), "\r")

        // Ensure modifyOtherKeys CSI m never pollutes SGR style or text output
        buffer.appendStream("hello\r\n")
        XCTAssertEqual(buffer.allLines(), ["hello"])
        XCTAssertEqual(responses.withLock { $0 }, ["\u{1B}[>4;1m", "\u{1B}[>4;2m", "\u{1B}[>4;0m"])
    }

    // MARK: - 5. TUI Character Width & Grid Alignment

    func testCharacterWidthEdgeCasesCJKVariationSelectorsZWJCombiningAndAmbiguous() {
        // East Asian Wide / Fullwidth vs Halfwidth
        XCTAssertEqual(TerminalCharacterWidth.columns("中"), 2)
        XCTAssertEqual(TerminalCharacterWidth.columns("가"), 2)
        XCTAssertEqual(TerminalCharacterWidth.columns("Ａ"), 2)
        XCTAssertEqual(TerminalCharacterWidth.columns("𠀀"), 2)
        XCTAssertEqual(TerminalCharacterWidth.columns("\u{17000}"), 2) // Tangut
        XCTAssertEqual(TerminalCharacterWidth.columns("\u{1B000}"), 2) // Kana Supplement
        XCTAssertEqual(TerminalCharacterWidth.columns("ｶ"), 1) // Halfwidth Katakana

        // Variation Selector U+FE0E (text) vs U+FE0F (emoji)
        XCTAssertEqual(TerminalCharacterWidth.columns("❤"), 1)
        XCTAssertEqual(TerminalCharacterWidth.columns("❤\u{FE0F}"), 2)
        XCTAssertEqual(TerminalCharacterWidth.columns("❤\u{FE0E}"), 1)
        XCTAssertEqual(TerminalCharacterWidth.columns("⌚"), 2)
        XCTAssertEqual(TerminalCharacterWidth.columns("⌚\u{FE0E}"), 1)
        XCTAssertEqual(TerminalCharacterWidth.columns("⚠"), 1)
        XCTAssertEqual(TerminalCharacterWidth.columns("⚠\u{FE0F}"), 2)
        XCTAssertEqual(TerminalCharacterWidth.columns("⚠\u{FE0E}"), 1)
        XCTAssertEqual(TerminalCharacterWidth.columns("1\u{FE0F}\u{20E3}"), 2)
        XCTAssertEqual(TerminalCharacterWidth.columns("中\u{FE0E}"), 2)

        // Emoji ZWJ, skin tones, and regional indicator flag pairs
        XCTAssertEqual(TerminalCharacterWidth.columns("👨‍👩‍👧"), 2)
        XCTAssertEqual(TerminalCharacterWidth.columns("👩‍💻"), 2)
        XCTAssertEqual(TerminalCharacterWidth.columns("👍🏽"), 2)
        XCTAssertEqual(TerminalCharacterWidth.columns("☝🏽"), 2)
        XCTAssertEqual(TerminalCharacterWidth.columns("🇨🇳"), 2)
        XCTAssertEqual(TerminalCharacterWidth.columns("🏴󠁧󠁢󠁥󠁮󠁧󠁿"), 2)

        // Box drawing & East Asian Ambiguous symbols stay 1 column for TUI frame alignment
        for ch: Character in ["─", "┌", "│", "┘", "█", "★", "→", "α"] {
            XCTAssertEqual(TerminalCharacterWidth.columns(ch), 1, "Expected 1 column for \(ch)")
        }

        // Combining marks & zero-width format/control scalars
        XCTAssertEqual(TerminalCharacterWidth.columns("e\u{0301}"), 1)
        XCTAssertEqual(TerminalCharacterWidth.columns("a\u{0300}\u{0323}"), 1)
        XCTAssertEqual(TerminalCharacterWidth.columns("\u{0301}"), 0)
        XCTAssertEqual(TerminalCharacterWidth.columns("\u{200D}"), 0)
        XCTAssertEqual(TerminalCharacterWidth.columns("\u{200B}"), 0)
        XCTAssertEqual(TerminalCharacterWidth.columns("\u{200C}"), 0)
        XCTAssertEqual(TerminalCharacterWidth.columns("\u{FEFF}"), 0)
        XCTAssertEqual(TerminalCharacterWidth.columns("\u{FE0E}"), 0)
        XCTAssertEqual(TerminalCharacterWidth.columns("\u{FE0F}"), 0)
        XCTAssertEqual(TerminalCharacterWidth.columns("\u{1161}"), 0) // Hangul Jungseong
        XCTAssertEqual(TerminalCharacterWidth.columns("\u{0000}"), 0)

        XCTAssertEqual(TerminalCharacterWidth.columns(of: "│中│❤️│⌚\u{FE0E}│"), 9)
    }

    func testTUIGridAlignmentWithSplitVariationSelectorShrinkAndBoxDrawing() {
        // Alternate screen: split ⌚ + U+FE0E shrinks cell from 2 -> 1 without leaving broken continuation
        let altBuffer = TerminalRingBuffer(maxLines: 50)
        altBuffer.setDimensions(columns: 20, rows: 5)
        altBuffer.appendStream("\u{1B}[?1049h│⌚")
        XCTAssertEqual(altBuffer.cursorPosition.column, 3)
        altBuffer.appendStream("\u{FE0E}")
        XCTAssertEqual(altBuffer.cursorPosition.column, 2)
        altBuffer.appendStream("│中│")
        XCTAssertEqual(altBuffer.cursorPosition.column, 6)
        XCTAssertEqual(altBuffer.screenLines?.first, "│⌚\u{FE0E}│中│")

        // Normal buffer: split ⌚ + U+FE0E shrinks active cell cleanly before next character
        let normalBuffer = TerminalRingBuffer(maxLines: 50)
        normalBuffer.setDimensions(columns: 20, rows: 5)
        normalBuffer.appendStream("│⌚")
        normalBuffer.appendStream("\u{FE0E}X")
        XCTAssertEqual(normalBuffer.cursorColumn, 3)
        XCTAssertEqual(normalBuffer.currentActiveLine, "│⌚\u{FE0E}X")
    }
}
