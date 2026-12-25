import Foundation

/// Consume SGR operands sequentially so RGB channel values never become style codes.
struct SGRStyle: Equatable {
    var foreground: String?
    var index: Int?
    var bold: Bool
    var dim = false
    var background: String? = nil
    var backgroundIndex: Int? = nil
    var italic = false
    var underline = false
    var strikethrough = false
    var inverse = false
    var linkURI: String? = nil

    private static let standard = ["#1E1E1E", "#FF453A", "#30D158", "#FFD60A", "#0A84FF", "#BF5AF2", "#64D2FF", "#FFFFFF", "#8E8E93", "#FF6961", "#77DD77", "#FDFD96", "#84B6F4", "#FDCAE1", "#B2FBA5", "#FFFFFF"]

    @inline(__always)
    private static func hexNibble(_ v: Int) -> UInt8 {
        v < 10 ? UInt8(0x30 + v) : UInt8(0x37 + v)
    }

    /// Formats clamped 0...255 RGB channels into `"#RRGGBB"` without Foundation `String(format:)` bridging.
    @inline(__always)
    static func hexColorString(r: Int, g: Int, b: Int) -> String {
        let rc = r < 0 ? 0 : (r > 255 ? 255 : r)
        let gc = g < 0 ? 0 : (g > 255 ? 255 : g)
        let bc = b < 0 ? 0 : (b > 255 ? 255 : b)
        var bytes: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) = (
            0x23,
            hexNibble(rc >> 4), hexNibble(rc & 0x0F),
            hexNibble(gc >> 4), hexNibble(gc & 0x0F),
            hexNibble(bc >> 4), hexNibble(bc & 0x0F)
        )
        return withUnsafeBytes(of: &bytes) { String(decoding: $0, as: UTF8.self) }
    }

    @inline(__always)
    var isDefault: Bool {
        !hasVisualAttributes && linkURI == nil
    }

    @inline(__always)
    private mutating func resetPreservingLink() {
        let activeLink = linkURI
        self = SGRStyle(foreground: nil, index: nil, bold: false)
        self.linkURI = activeLink
    }

    mutating func apply(param: String) {
        if param.isEmpty {
            resetPreservingLink()
            return
        }
        let handled: Bool = param.utf8.withContiguousStorageIfAvailable { buf in
            self.apply(utf8Bytes: buf)
            return true
        } ?? false
        if !handled {
            let bytes = Array(param.utf8)
            bytes.withUnsafeBufferPointer { buf in
                self.apply(utf8Bytes: buf)
            }
        }
    }

    /// Zero-allocation SGR parameter parser operating directly over UTF-8 parameter bytes.
    mutating func apply(utf8Bytes bytes: UnsafeBufferPointer<UInt8>) {
        let count = bytes.count
        if count == 0 {
            resetPreservingLink()
            return
        }
        // Reject private/non-SGR parameter prefixes (e.g. '>', '<', '=', '?') and detect colon subparams.
        var hasColon = false
        var idx = 0
        while idx < count {
            let b = bytes[idx]
            if b >= 0x30 && b <= 0x39 {
                idx += 1
            } else if b == 0x3B {
                idx += 1
            } else if b == 0x3A {
                hasColon = true
                idx += 1
            } else {
                return
            }
        }

        if hasColon {
            applyColonSeparated(utf8Bytes: bytes)
            return
        }

        // Fast zero-allocation semicolon-separated integer scan
        @inline(__always)
        func readNextInt(pos: inout Int) -> Int? {
            if pos > count { return nil }
            var value = 0
            while pos < count {
                let b = bytes[pos]
                if b == 0x3B {
                    pos += 1
                    return value
                }
                value = min(value &* 10 &+ Int(b &- 0x30), 65_535)
                pos += 1
            }
            pos = count + 1
            return value
        }

        var pos = 0
        while let code = readNextInt(pos: &pos) {
            switch code {
            case 0:
                resetPreservingLink()
            case 1: bold = true
            case 2: dim = true
            case 3: italic = true
            case 4: underline = true
            case 7: inverse = true
            case 9: strikethrough = true
            case 22: bold = false; dim = false
            case 23: italic = false
            case 24: underline = false
            case 27: inverse = false
            case 29: strikethrough = false
            case 49: background = nil; backgroundIndex = nil
            case 40...47:
                let slot = code - 40
                backgroundIndex = slot; background = Self.standard[slot]
            case 100...107:
                let slot = code - 92
                backgroundIndex = slot; background = Self.standard[slot]
            case 39: foreground = nil; index = nil
            case 30...37:
                let slot = code - 30
                index = slot; foreground = Self.standard[slot]
            case 90...97:
                let slot = code - 82
                index = slot; foreground = Self.standard[slot]
            case 38, 48, 58:
                let savedPos = pos
                guard let mode = readNextInt(pos: &pos) else { break }
                if mode == 2 {
                    guard let r = readNextInt(pos: &pos),
                          let g = readNextInt(pos: &pos),
                          let b = readNextInt(pos: &pos) else {
                        pos = count + 1
                        break
                    }
                    if code != 58 {
                        let color = Self.hexColorString(r: r, g: g, b: b)
                        if code == 38 { foreground = color; index = nil }
                        else { background = color; backgroundIndex = nil }
                    }
                } else if mode == 5 {
                    guard let slot = readNextInt(pos: &pos) else {
                        pos = count + 1
                        break
                    }
                    if code != 58 {
                        let color = VTParser.colorFrom256Palette(slot)
                        let paletteIndex = (slot >= 0 && slot < 16) ? slot : nil
                        if code == 38 { foreground = color; index = paletteIndex }
                        else { background = color; backgroundIndex = paletteIndex }
                    }
                } else {
                    pos = savedPos
                }
            default:
                break
            }
        }
    }

    private mutating func applyColonSeparated(utf8Bytes bytes: UnsafeBufferPointer<UInt8>) {
        let param = String(decoding: bytes, as: UTF8.self)
        var codes: [Int] = []
        for segment in param.split(separator: ";", omittingEmptySubsequences: false) {
            if !segment.contains(":") {
                if let code = Int(segment) {
                    codes.append(code)
                } else if segment.isEmpty {
                    codes.append(0)
                }
                continue
            }
            let subparts = segment.split(separator: ":", omittingEmptySubsequences: false)
            guard let lead = subparts.first, let leadCode = Int(lead) else { continue }
            switch leadCode {
            case 4:
                if subparts.count >= 2, subparts[1] == "0" {
                    codes.append(24)
                } else {
                    codes.append(4)
                }
            case 38, 48:
                guard subparts.count >= 3, let mode = Int(subparts[1]) else { continue }
                if mode == 5 {
                    codes.append(contentsOf: [leadCode, 5, Int(subparts[2]) ?? 0])
                } else if mode == 2, subparts.count >= 5 {
                    // ITU T.416 allows either 38:2:R:G:B (5 parts) or 38:2:CS:R:G:B (6 parts)
                    let rIndex = subparts.count >= 6 ? 3 : 2
                    let r = Int(subparts[rIndex]) ?? 0
                    let g = Int(subparts[rIndex + 1]) ?? 0
                    let b = Int(subparts[rIndex + 2]) ?? 0
                    codes.append(contentsOf: [leadCode, 2, r, g, b])
                }
            default:
                codes.append(leadCode)
            }
        }
        apply(codes)
    }

    mutating func apply(_ input: [Int]) {
        let codes = input.isEmpty ? [0] : input
        var offset = 0
        while offset < codes.count {
            let code = codes[offset]
            switch code {
            case 0:
                resetPreservingLink()
            case 1: bold = true
            case 2: dim = true
            case 3: italic = true
            case 4: underline = true
            case 7: inverse = true
            case 9: strikethrough = true
            case 22: bold = false; dim = false
            case 23: italic = false
            case 24: underline = false
            case 27: inverse = false
            case 29: strikethrough = false
            case 49: background = nil; backgroundIndex = nil
            case 40...47, 100...107:
                let slot = code < 100 ? code - 40 : code - 100 + 8
                backgroundIndex = slot; background = Self.standard[slot]
            case 39: foreground = nil; index = nil
            case 30...37, 90...97:
                let slot = code < 90 ? code - 30 : code - 90 + 8
                index = slot; foreground = Self.standard[slot]
            case 38, 48, 58:
                if offset + 1 < codes.count, codes[offset + 1] == 2 {
                    if offset + 4 < codes.count {
                        if code != 58 {
                            let color = Self.hexColorString(r: codes[offset + 2], g: codes[offset + 3], b: codes[offset + 4])
                            if code == 38 { foreground = color; index = nil }
                            else { background = color; backgroundIndex = nil }
                        }
                        offset += 4
                    } else {
                        offset = codes.count
                    }
                } else if offset + 1 < codes.count, codes[offset + 1] == 5 {
                    if offset + 2 < codes.count {
                        if code != 58 {
                            let slot = codes[offset + 2]
                            let color = VTParser.colorFrom256Palette(slot)
                            let paletteIndex = (0..<16).contains(slot) ? slot : nil
                            if code == 38 { foreground = color; index = paletteIndex }
                            else { background = color; backgroundIndex = paletteIndex }
                        }
                        offset += 2
                    } else {
                        offset = codes.count
                    }
                }
            default: break
            }
            offset += 1
        }
    }
    var hasVisualAttributes: Bool {
        foreground != nil || index != nil || bold || dim || background != nil || backgroundIndex != nil || italic || underline || strikethrough || inverse
    }

    func visualEquals(_ other: SGRStyle) -> Bool {
        foreground == other.foreground &&
        index == other.index &&
        bold == other.bold &&
        dim == other.dim &&
        background == other.background &&
        backgroundIndex == other.backgroundIndex &&
        italic == other.italic &&
        underline == other.underline &&
        strikethrough == other.strikethrough &&
        inverse == other.inverse
    }

    var escapeSequence: String {
        var codes = ["0"]
        if bold { codes.append("1") }
        if dim { codes.append("2") }
        if italic { codes.append("3") }
        if underline { codes.append("4") }
        if inverse { codes.append("7") }
        if strikethrough { codes.append("9") }
        func appendColor(_ hex: String?, index: Int?, foreground: Bool) {
            if let index {
                codes.append(String(index < 8 ? (foreground ? 30 : 40) + index : (foreground ? 90 : 100) + index - 8))
            } else if let hex, let rgb = UInt32(hex.dropFirst(), radix: 16) {
                codes.append("\(foreground ? 38 : 48);2;\((rgb >> 16) & 255);\((rgb >> 8) & 255);\(rgb & 255)")
            }
        }
        appendColor(foreground, index: index, foreground: true)
        appendColor(background, index: backgroundIndex, foreground: false)
        return "\u{1B}[" + codes.joined(separator: ";") + "m"
    }

}
