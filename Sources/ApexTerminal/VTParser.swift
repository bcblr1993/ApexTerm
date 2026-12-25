import Foundation

public struct FormattedSpan: Sendable, Equatable {
    public let text: String
    public let foregroundColorHex: String?
    public let isBold: Bool
    public let ansiColorIndex: Int?
    public var backgroundColorHex: String? = nil
    public var backgroundANSIColorIndex: Int? = nil
    public var isDim = false
    public var isItalic = false
    public var isUnderlined = false
    public var isStrikethrough = false
    public var isInverse = false
    public var linkURI: String? = nil
    
    public init(text: String, foregroundColorHex: String? = nil, isBold: Bool = false, ansiColorIndex: Int? = nil) {
        self.text = text
        self.foregroundColorHex = foregroundColorHex
        self.isBold = isBold
        self.ansiColorIndex = ansiColorIndex
    }
}

/// ANSI and VT100 stream parser
public final class VTParser: Sendable {
    private static let allowedOSC8Schemes: Set<String> = ["http", "https", "file", "ssh", "ftp", "mailto"]
    private static let maxOSC8URILength = 2048

    public init() {}

    /// Parses an OSC payload for `8;<params>;<uri>`, returning `(true, uri)` when it is an OSC 8 hyperlink command.
    public static func parseOSC8LinkURI(_ payload: String) -> (isOSC8: Bool, uri: String?) {
        guard payload.hasPrefix("8;") else { return (false, nil) }
        let after8 = payload.dropFirst(2)
        guard let separator = after8.firstIndex(of: ";") else { return (true, nil) }
        let rawURI = String(after8[after8.index(after: separator)...])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawURI.isEmpty, rawURI.count <= maxOSC8URILength else {
            return (true, nil)
        }
        let cleaned = String(rawURI.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F })
        guard !cleaned.isEmpty,
              let url = URL(string: cleaned),
              let scheme = url.scheme?.lowercased(),
              allowedOSC8Schemes.contains(scheme) else {
            return (true, nil)
        }
        return (true, cleaned)
    }
    
    @inline(__always)
    private func span(_ text: String, style: SGRStyle) -> FormattedSpan {
        var result = FormattedSpan(text: text, foregroundColorHex: style.foreground, isBold: style.bold, ansiColorIndex: style.index)
        result.backgroundColorHex = style.background
        result.backgroundANSIColorIndex = style.backgroundIndex
        result.isDim = style.dim
        result.isItalic = style.italic
        result.isUnderlined = style.underline
        result.isStrikethrough = style.strikethrough
        result.isInverse = style.inverse
        result.linkURI = style.linkURI
        return result
    }

    /// Parse raw terminal output into readable text and formatted spans via UTF-8 byte scanning and slice flushing.
    public func parseANSI(_ raw: String) -> [FormattedSpan] {
        guard !raw.isEmpty else { return [] }
        if let result = raw.utf8.withContiguousStorageIfAvailable({ buf in
            self.parseANSIUTF8(buf, originalString: raw)
        }) {
            return result
        }
        var copy = raw
        copy.makeContiguousUTF8()
        return copy.utf8.withContiguousStorageIfAvailable { buf in
            self.parseANSIUTF8(buf, originalString: copy)
        } ?? []
    }

    private func parseANSIUTF8(_ buf: UnsafeBufferPointer<UInt8>, originalString: String) -> [FormattedSpan] {
        let count = buf.count
        var style = SGRStyle(foreground: nil, index: nil, bold: false)

        // Fast scan for the first ESC (0x1B) byte; plain lines return in O(N) with zero copies.
        var i = 0
        while i < count && buf[i] != 0x1B {
            i += 1
        }
        if i == count {
            return [span(originalString, style: style)]
        }

        var spans: [FormattedSpan] = []
        spans.reserveCapacity(max(4, count / 16))
        var textStart = 0

        while i < count {
            if buf[i] != 0x1B {
                i += 1
                continue
            }

            // Flush accumulated plain UTF-8 slice before handling ESC
            if i > textStart {
                let slice = String(decoding: UnsafeBufferPointer(rebasing: buf[textStart..<i]), as: UTF8.self)
                spans.append(span(slice, style: style))
            }

            let nextIndex = i + 1
            guard nextIndex < count else {
                i = count
                textStart = count
                break
            }
            let nextByte = buf[nextIndex]
            if nextByte == 0x5B { // '[' -> CSI
                var j = nextIndex + 1
                let paramStart = j
                var paramEnd = j
                var hasIntermediates = false
                var foundFinal = false
                while j < count {
                    let c = buf[j]
                    if c >= 0x30 && c <= 0x3F { // ECMA-48 parameter bytes (0-9:;<=>?)
                        if hasIntermediates { break }
                        j += 1
                        paramEnd = j
                    } else if c >= 0x21 && c <= 0x2F { // ECMA-48 intermediate bytes (!"#$%&'()*+,-./)
                        hasIntermediates = true
                        j += 1
                    } else if c == 0x20 { // Space intermediate (e.g. DECSCUSR `\e[6 q`)
                        let afterSpace = j + 1
                        if afterSpace < count {
                            let sb = buf[afterSpace]
                            if sb == 0x71 || sb == 0x40 || sb == 0x41 || sb == 0x50 || sb == 0x51 || sb == 0x52 || sb == 0x7E {
                                hasIntermediates = true
                                j = afterSpace
                            } else {
                                break
                            }
                        } else {
                            break
                        }
                    } else if c >= 0x40 && c <= 0x7E { // ECMA-48 final byte (@A-Z[\]^_`a-z{|}~)
                        foundFinal = true
                        break
                    } else {
                        break
                    }
                }
                if foundFinal && j < count {
                    if buf[j] == 0x6D && !hasIntermediates { // 'm' -> SGR
                        let firstParam: UInt8 = paramStart < paramEnd ? buf[paramStart] : 0
                        if firstParam != 0x3F && firstParam != 0x3E && firstParam != 0x3C && firstParam != 0x3D {
                            style.apply(utf8Bytes: UnsafeBufferPointer(rebasing: buf[paramStart..<paramEnd]))
                        }
                    }
                    i = j + 1
                    textStart = i
                    continue
                } else {
                    i = nextIndex
                    textStart = i
                    continue
                }
            } else if nextByte == 0x5D { // ']' -> OSC
                let payloadStart = nextIndex + 1
                var j = payloadStart
                while j < count && buf[j] != 0x07 && buf[j] != 0x1B {
                    j += 1
                }
                guard j < count else {
                    i = count
                    textStart = count
                    break
                }
                let payloadEnd = j
                if buf[j] == 0x1B {
                    let afterEsc = j + 1
                    guard afterEsc < count else {
                        i = count
                        textStart = count
                        break
                    }
                    if buf[afterEsc] == 0x5C { // ST: ESC \
                        if payloadEnd - payloadStart >= 2 && buf[payloadStart] == 0x38 && buf[payloadStart + 1] == 0x3B {
                            let oscPayload = String(decoding: UnsafeBufferPointer(rebasing: buf[payloadStart..<payloadEnd]), as: UTF8.self)
                            let parsedLink = Self.parseOSC8LinkURI(oscPayload)
                            if parsedLink.isOSC8 {
                                style.linkURI = parsedLink.uri
                            }
                        }
                        i = afterEsc + 1
                        textStart = i
                        continue
                    } else {
                        // ESC started a new sequence rather than terminating OSC with ST
                        i = j
                        textStart = i
                        continue
                    }
                } else {
                    if payloadEnd - payloadStart >= 2 && buf[payloadStart] == 0x38 && buf[payloadStart + 1] == 0x3B {
                        let oscPayload = String(decoding: UnsafeBufferPointer(rebasing: buf[payloadStart..<payloadEnd]), as: UTF8.self)
                        let parsedLink = Self.parseOSC8LinkURI(oscPayload)
                        if parsedLink.isOSC8 {
                            style.linkURI = parsedLink.uri
                        }
                    }
                    i = j + 1
                    textStart = i
                    continue
                }
            } else if nextByte == 0x50 || nextByte == 0x5E || nextByte == 0x5F || nextByte == 0x58 { // DCS/PM/APC/SOS ('P','^','_','X')
                var k = nextIndex + 1
                var foundST = false
                while k + 1 < count {
                    if buf[k] == 0x1B && buf[k + 1] == 0x5C {
                        i = k + 2
                        textStart = i
                        foundST = true
                        break
                    }
                    k += 1
                }
                if foundST {
                    continue
                }
                i = count
                textStart = count
                break
            } else if nextByte == 0x28 || nextByte == 0x29 || nextByte == 0x2A || nextByte == 0x2B ||
                      nextByte == 0x2D || nextByte == 0x2E || nextByte == 0x2F || nextByte == 0x25 ||
                      nextByte == 0x23 || nextByte == 0x20 { // 3-byte ESC sequence: "()*+-./%# "
                let designator = nextIndex + 1
                i = designator < count ? designator + 1 : count
                textStart = i
                continue
            } else {
                i = nextIndex + 1
                textStart = i
                continue
            }
        }

        if textStart < count {
            let slice = String(decoding: UnsafeBufferPointer(rebasing: buf[textStart..<count]), as: UTF8.self)
            spans.append(span(slice, style: style))
        }
        return spans
    }

    private static let palette256Table: [String] = {
        var table = [String]()
        table.reserveCapacity(256)
        let standard16 = [
            "#000000", "#CD0000", "#00CD00", "#CDCD00",
            "#0000EE", "#CD00CD", "#00CDCD", "#E5E5E5",
            "#7F7F7F", "#FF0000", "#00FF00", "#FFFF00",
            "#5C5CFF", "#FF00FF", "#00FFFF", "#FFFFFF"
        ]
        table.append(contentsOf: standard16)
        let levels = [0, 95, 135, 175, 215, 255]
        for offset in 0..<216 {
            let r = levels[offset / 36]
            let g = levels[(offset % 36) / 6]
            let b = levels[offset % 6]
            table.append(SGRStyle.hexColorString(r: r, g: g, b: b))
        }
        for offset in 0..<24 {
            let gray = offset * 10 + 8
            table.append(SGRStyle.hexColorString(r: gray, g: gray, b: gray))
        }
        return table
    }()

    public static func colorFrom256Palette(_ index: Int) -> String {
        let idx = index < 0 ? 0 : (index > 255 ? 255 : index)
        return palette256Table[idx]
    }
}
