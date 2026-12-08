import XCTest
@testable import ApexSSH

private final class ZmodemTestBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T

    init(_ initial: T) {
        self.storage = initial
    }

    func withValue<R>(_ body: (inout T) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&storage)
    }

    var value: T {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

final class V33ZmodemTests: XCTestCase {

    // MARK: - Helpers

    private func makeTempDirectory(name: String = UUID().uuidString) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ApexZmodemTests-\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func cleanup(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - 1. CRC-16 & CRC-32 Vectors

    func testCRC16XModemAndCRC32StandardVectors() {
        let checkBytes = Array("123456789".utf8)
        XCTAssertEqual(ZmodemCRC.crc16(checkBytes), 0x31C3)
        XCTAssertEqual(ZmodemCRC.crc32(checkBytes), 0xCBF4_3926)

        // ZRQINIT all-zero payload CRC-16 is 0x0000
        XCTAssertEqual(ZmodemCRC.crc16([0, 0, 0, 0, 0]), 0x0000)

        // lrzsz ZRINIT [0x01, 0x00, 0x00, 0x00, 0x23] -> CRC-16 0xBE50
        XCTAssertEqual(ZmodemCRC.crc16([0x01, 0x00, 0x00, 0x00, 0x23]), 0xBE50)
    }

    // MARK: - 2. Header Encoding & Decoding (ZHEX / ZBIN / ZBIN32)

    func testHeaderEncodingAndDecodingAllFormats() {
        let testHeaders: [ZmodemHeader] = [
            ZmodemHeader(encoding: .hex, type: .zrqinit),
            ZmodemHeader(encoding: .hex, type: .zrinit, bufferSize: 0, capabilities: [.canFullDuplex, .canOverlapIO, .canFC32]),
            ZmodemHeader(encoding: .hex, type: .zrpos, position: 0x1234_5678),
            ZmodemHeader(encoding: .hex, type: .zfin),
            ZmodemHeader(encoding: .bin16, type: .zfile, p0: 1, p1: 2, p2: 3, p3: 4),
            ZmodemHeader(encoding: .bin16, type: .zdata, position: 0x0018_1113), // contains ZDLE/XON/XOFF bytes!
            ZmodemHeader(encoding: .bin32, type: .zdata, position: 0x9013_1811), // high-bit + ZDLE/XON/XOFF bytes!
            ZmodemHeader(encoding: .bin32, type: .zeof, position: 65_536),
            ZmodemHeader(encoding: .bin32, type: .zsinit, p0: 0, p1: 0, p2: 0, p3: 0x40),
            ZmodemHeader(encoding: .hex, type: .zcan)
        ]

        for header in testHeaders {
            let wire = header.encode()
            var decoder = ZmodemFrameDecoder()
            let events = decoder.consume(wire)
            XCTAssertEqual(events, [.header(header)], "Failed roundtrip for \(header)")
        }

        // Verify exact lrzsz wire format for ZRQINIT & ZRINIT
        let zrqinitWire = ZmodemHeader(encoding: .hex, type: .zrqinit).encode()
        XCTAssertEqual(String(data: zrqinitWire, encoding: .ascii), "**\u{18}B00000000000000\r\n\u{11}")

        let zrinitWire = ZmodemHeader(
            encoding: .hex,
            type: .zrinit,
            bufferSize: 0,
            capabilities: [.canFullDuplex, .canOverlapIO, .canFC32]
        ).encode()
        XCTAssertEqual(String(data: zrinitWire, encoding: .ascii), "**\u{18}B0100000023be50\r\n\u{11}")
    }

    // MARK: - 3. ZDLE Escaping & Subpackets (CRC-16 / CRC-32)

    func testZDLEEscapingAndDataSubpacketsAcrossFullByteAlphabet() {
        var payload = Data((0...255).map { UInt8($0) })
        // Include explicit @\r and @\x8D sequences and flow-control bytes
        payload.append(contentsOf: [0x40, 0x0D, 0xC0, 0x8D, 0x18, 0x18, 0x10, 0x90, 0x11, 0x91, 0x13, 0x93, 0x7F, 0xFF])

        for useCRC32 in [false, true] {
            for escapeCtl in [false, true] {
                for end: ZmodemSubpacketEnd in [.zcrce, .zcrcg, .zcrcq, .zcrcw] {
                    let wire = ZmodemEscaping.encodeDataSubpacket(
                        payload,
                        end: end,
                        useCRC32: useCRC32,
                        escapeControlChars: escapeCtl
                    )
                    // Ensure no unescaped ZDLE+ZDLE exists inside encoded stream
                    var decoder = ZmodemFrameDecoder()
                    decoder.expectDataSubpacket(useCRC32: useCRC32)
                    // Feed 1 byte at a time to test incremental escaping state
                    var events: [ZmodemDecoderEvent] = []
                    for byte in wire {
                        events.append(contentsOf: decoder.consume(Data([byte])))
                    }
                    XCTAssertEqual(events, [.dataSubpacket(payload: payload, end: end)])
                }
            }
        }
    }

    // MARK: - 4. Stream Detector (rz / sz Headers & Packet Splits)

    func testStreamDetectorDetectsSZAndRZAcrossEveryByteSplit() {
        let szStream = Data("Starting transfer...\r\nrz\r**\u{18}B00000000000000\r\n\u{11}".utf8)
        let szBytes = Array(szStream)
        for split in 0...szBytes.count {
            var detector = ZmodemStreamDetector()
            let r1 = detector.consume(Data(szBytes.prefix(split)))
            var combinedPassthrough = r1.passthroughData
            var trigger = r1.detectedTrigger
            if trigger == nil {
                let r2 = detector.consume(Data(szBytes.dropFirst(split)))
                combinedPassthrough.append(r2.passthroughData)
                trigger = r2.detectedTrigger
            }
            XCTAssertEqual(String(data: combinedPassthrough, encoding: .utf8), "Starting transfer...\r\n", "split=\(split)")
            guard case .receiveReady(let header) = trigger else {
                XCTFail("Expected receiveReady trigger at split=\(split)")
                return
            }
            XCTAssertEqual(header.type, .zrqinit)

            // Also verify ZmodemTransferSession consumes the split cleanly including trailing XON
            let tmpDir = FileManager.default.temporaryDirectory
            let session = ZmodemTransferSession(downloadDirectory: tmpDir, onSendBytes: { _ in })
            let p1 = session.consumeIncomingBytes(Data(szBytes.prefix(split)))
            let p2 = session.consumeIncomingBytes(Data(szBytes.dropFirst(split)))
            XCTAssertEqual(String(data: p1 + p2, encoding: .utf8), "Starting transfer...\r\n", "session split=\(split)")
            XCTAssertTrue(session.isActive)
        }

        let rzStream = Data("rz waiting to receive.**\u{18}B0100000023be50\r\n\u{11}".utf8)
        var detector = ZmodemStreamDetector()
        let result = detector.consume(rzStream)
        XCTAssertEqual(String(data: result.passthroughData, encoding: .utf8), "rz waiting to receive.")
        guard case .sendRequested(let rzHeader) = result.detectedTrigger else {
            XCTFail("Expected sendRequested trigger")
            return
        }
        XCTAssertEqual(rzHeader.type, .zrinit)
        XCTAssertTrue(rzHeader.capabilities.contains(.canFC32))
    }

    func testStreamDetectorPassesNormalTerminalOutputWithWildcardAndRZ() {
        var detector = ZmodemStreamDetector()
        let normal = Data("echo *\r\nfile1 file2\r\nrz --help\r\n$ ".utf8)
        let res = detector.consume(normal)
        let flushed = detector.flushIdlePending()
        XCTAssertNil(res.detectedTrigger)
        XCTAssertEqual(res.passthroughData + flushed, normal)
    }

    // MARK: - 5. Full In-Memory Loopback: Multi-Chunk & Multi-File Roundtrip

    func testFullInMemoryLoopbackMultiFileSendAndReceive() throws {
        let srcDir = try makeTempDirectory(name: "src-\(UUID().uuidString)")
        let dstDir = try makeTempDirectory(name: "dst-\(UUID().uuidString)")
        defer { cleanup(srcDir); cleanup(dstDir) }

        let file1URL = srcDir.appendingPathComponent("alpha.bin")
        var binaryPayload = Data()
        for i in 0..<9500 {
            binaryPayload.append(UInt8(i & 0xFF))
        }
        try binaryPayload.write(to: file1URL)

        let file2URL = srcDir.appendingPathComponent("empty.txt")
        try Data().write(to: file2URL)

        let file3URL = srcDir.appendingPathComponent("notes.txt")
        let textPayload = Data(String(repeating: "AetherTerm ZMODEM test line @\r\n", count: 120).utf8)
        try textPayload.write(to: file3URL)

        final class PipeBox: @unchecked Sendable {
            var sender: ZmodemTransferSession?
            var receiver: ZmodemTransferSession?
            var receiverProgress: [ZmodemTransferProgress] = []
            var senderProgress: [ZmodemTransferProgress] = []
            var passthrough = Data()
        }

        let box = PipeBox()

        let receiver = ZmodemTransferSession(
            downloadDirectory: dstDir,
            chunkSize: 512,
            preferCRC32: true,
            onSendBytes: { data in
                // Feed in tiny 37-byte chunks to stress framing across splits
                var offset = 0
                while offset < data.count {
                    let end = min(data.count, offset + 37)
                    box.sender?.consumeIncomingBytes(data.subdata(in: offset..<end))
                    offset = end
                }
            },
            onPassthroughBytes: { data in
                box.passthrough.append(data)
            },
            onProgress: { progress in
                box.receiverProgress.append(progress)
            }
        )

        let sender = ZmodemTransferSession(
            downloadDirectory: srcDir,
            chunkSize: 512,
            preferCRC32: true,
            onSendBytes: { data in
                var offset = 0
                while offset < data.count {
                    let end = min(data.count, offset + 41)
                    box.receiver?.consumeIncomingBytes(data.subdata(in: offset..<end))
                    offset = end
                }
            },
            onProgress: { progress in
                box.senderProgress.append(progress)
            }
        )

        box.sender = sender
        box.receiver = receiver

        // Simulate `rz\r` banner + ZRQINIT from remote `sz`
        try sender.startSending(files: [file1URL, file2URL, file3URL], sendZRQINIT: false)
        // Drive via ZRINIT detection or sendZRQINIT:
        try sender.startSending(files: [file1URL, file2URL, file3URL], sendZRQINIT: true)

        // Trailing shell prompt after completion should pass through cleanly
        let promptTail = Data("\r\nuser@host:~$ ".utf8)
        let tailOut = receiver.consumeIncomingBytes(promptTail)
        XCTAssertEqual(tailOut, promptTail)

        XCTAssertEqual(receiver.currentProgress.phase, .completed)
        XCTAssertEqual(sender.currentProgress.phase, .completed)
        XCTAssertEqual(receiver.currentProgress.completedFiles.count, 3)
        XCTAssertEqual(sender.currentProgress.completedFiles.count, 3)
        XCTAssertEqual(receiver.currentProgress.fractionCompleted, 1.0, accuracy: 0.0001)
        XCTAssertFalse(receiver.isActive)
        XCTAssertFalse(sender.isActive)

        XCTAssertEqual(try Data(contentsOf: dstDir.appendingPathComponent("alpha.bin")), binaryPayload)
        XCTAssertEqual(try Data(contentsOf: dstDir.appendingPathComponent("empty.txt")), Data())
        XCTAssertEqual(try Data(contentsOf: dstDir.appendingPathComponent("notes.txt")), textPayload)
    }

    func testRemoteRZRequestTriggersUploadAfterSelection() throws {
        let srcDir = try makeTempDirectory(name: "rz-src-\(UUID().uuidString)")
        let dstDir = try makeTempDirectory(name: "rz-dst-\(UUID().uuidString)")
        defer { cleanup(srcDir); cleanup(dstDir) }

        let fileURL = srcDir.appendingPathComponent("upload.dat")
        let payload = Data((0..<4096).map { UInt8(($0 * 7) & 0xFF) })
        try payload.write(to: fileURL)

        let requestedHeader = ZmodemTestBox<ZmodemHeader?>(nil)
        let receiverCapturedBytes = ZmodemTestBox(Data())

        // Receiver simulates remote `rz` sending ZRINIT
        let zrinit = ZmodemHeader(
            encoding: .hex,
            type: .zrinit,
            bufferSize: 1024, // test windowed ZACK mode
            capabilities: [.canFullDuplex, .canOverlapIO, .canFC32]
        ).encode()

        let localSender = ZmodemTransferSession(
            downloadDirectory: srcDir,
            chunkSize: 512,
            preferCRC32: true,
            onSendBytes: { chunk in receiverCapturedBytes.withValue { $0.append(chunk) } },
            onSendRequested: { header in requestedHeader.withValue { $0 = header } }
        )

        localSender.consumeIncomingBytes(Data("rz waiting to receive.".utf8) + zrinit)
        XCTAssertEqual(requestedHeader.value?.type, .zrinit)
        XCTAssertEqual(localSender.currentProgress.phase, .awaitingFiles)

        try localSender.startSending(files: [fileURL])
        // Local sender should immediately emit ZFILE + ZFILE subpacket
        var remoteDecoder = ZmodemFrameDecoder()
        let zfileEvents = remoteDecoder.consume(receiverCapturedBytes.value)
        guard case .header(let zfileHeader) = zfileEvents.first, zfileHeader.type == .zfile else {
            XCTFail("Expected ZFILE header from sender")
            return
        }
        // Finish driving upload using CRC-16/32 acks
        receiverCapturedBytes.withValue { $0.removeAll() }
        localSender.consumeIncomingBytes(ZmodemHeader(encoding: .hex, type: .zrpos, position: 0).encode())
        // Windowed mode (bufferSize = 1024) sends first 1024 bytes ending with ZCRCW and waits for ZACK
        localSender.consumeIncomingBytes(ZmodemHeader(encoding: .hex, type: .zack, position: 1024).encode())
        localSender.consumeIncomingBytes(ZmodemHeader(encoding: .hex, type: .zack, position: 2048).encode())
        localSender.consumeIncomingBytes(ZmodemHeader(encoding: .hex, type: .zack, position: 3072).encode())
        // Final window hits EOF and sends ZEOF
        localSender.consumeIncomingBytes(ZmodemHeader(encoding: .hex, type: .zrinit, bufferSize: 1024, capabilities: [.canFullDuplex, .canFC32]).encode())
        localSender.consumeIncomingBytes(ZmodemHeader(encoding: .hex, type: .zfin).encode())

        XCTAssertEqual(localSender.currentProgress.phase, .completed)
        XCTAssertTrue(receiverCapturedBytes.value.suffix(2) == ZmodemConstants.overAndOut)
    }

    // MARK: - 6. ZRPOS Resume & Corrupted Chunk Retransmission

    func testZRPOSResumeFromOffsetAndCorruptedChunkRecovery() throws {
        let srcDir = try makeTempDirectory(name: "resume-src-\(UUID().uuidString)")
        let dstDir = try makeTempDirectory(name: "resume-dst-\(UUID().uuidString)")
        defer { cleanup(srcDir); cleanup(dstDir) }

        let fileURL = srcDir.appendingPathComponent("resume.bin")
        let payload = Data((0..<4096).map { UInt8(($0 * 3) & 0xFF) })
        try payload.write(to: fileURL)

        // Part A: Direct ZRPOS(offset: 2048) resume test on sender
        let wireSent = ZmodemTestBox(Data())
        let sender = ZmodemTransferSession(
            downloadDirectory: srcDir,
            chunkSize: 512,
            preferCRC32: true,
            onSendBytes: { chunk in wireSent.withValue { $0.append(chunk) } }
        )
        try sender.startSending(files: [fileURL], sendZRQINIT: true)
        wireSent.withValue { $0.removeAll() }
        sender.consumeIncomingBytes(
            ZmodemHeader(encoding: .hex, type: .zrinit, bufferSize: 0, capabilities: [.canFullDuplex, .canFC32]).encode()
        )
        wireSent.withValue { $0.removeAll() }

        // Request resume from offset 2048
        sender.consumeIncomingBytes(ZmodemHeader(encoding: .hex, type: .zrpos, position: 2048).encode())
        var decoder = ZmodemFrameDecoder()
        var decodedData = Data()
        var sawZDATAOffset: UInt32?
        var sawZEOFOffset: UInt32?

        for byte in wireSent.value {
            for event in decoder.consume(Data([byte])) {
                switch event {
                case .header(let h) where h.type == .zdata:
                    sawZDATAOffset = h.position
                    decoder.expectDataSubpacket(useCRC32: h.encoding == .bin32)
                case .dataSubpacket(let chunk, _):
                    decodedData.append(chunk)
                case .header(let h) where h.type == .zeof:
                    sawZEOFOffset = h.position
                default:
                    break
                }
            }
        }

        XCTAssertEqual(sawZDATAOffset, 2048)
        XCTAssertEqual(sawZEOFOffset, 4096)
        XCTAssertEqual(decodedData, payload.subdata(in: 2048..<4096))

        // Part B: Loopback with injected corruption triggers ZRPOS recovery
        final class FaultState: @unchecked Sendable {
            var injectedCorruption = false
            var sender: ZmodemTransferSession?
            var receiver: ZmodemTransferSession?
            var sawZRPOSResume = false
        }
        let fault = FaultState()

        let recoveryReceiver = ZmodemTransferSession(
            downloadDirectory: dstDir,
            chunkSize: 512,
            preferCRC32: true,
            onSendBytes: { data in
                var probe = ZmodemFrameDecoder()
                for event in probe.consume(data) {
                    if case .header(let h) = event, h.type == .zrpos, h.position > 0 {
                        fault.sawZRPOSResume = true
                    }
                }
                fault.sender?.consumeIncomingBytes(data)
            }
        )

        let recoverySender = ZmodemTransferSession(
            downloadDirectory: srcDir,
            chunkSize: 512,
            preferCRC32: true,
            onSendBytes: { data in
                var mutated = data
                // Corrupt one byte mid-ZDATA burst on first attempt (with remoteBufferSize = 1024 window)
                if !fault.injectedCorruption && mutated.count > 700 {
                    fault.injectedCorruption = true
                    let targetIdx = mutated.count / 2
                    mutated[targetIdx] ^= 0xFF
                }
                fault.receiver?.consumeIncomingBytes(mutated)
            }
        )
        fault.sender = recoverySender
        fault.receiver = recoveryReceiver

        try recoverySender.startSending(files: [fileURL], sendZRQINIT: true)

        XCTAssertTrue(fault.injectedCorruption)
        XCTAssertTrue(fault.sawZRPOSResume)
        XCTAssertEqual(recoveryReceiver.currentProgress.phase, .completed)
        XCTAssertEqual(try Data(contentsOf: dstDir.appendingPathComponent("resume.bin")), payload)
    }

    // MARK: - 7. Security Hardening: Path Traversal, Max Size & Overwrite Safety

    func testPathTraversalRejectionAndBasenameSanitization() throws {
        let maliciousNames = [
            "",
            "   ",
            ".",
            "..",
            "../secret.txt",
            "../../etc/passwd",
            "foo/../../bar.txt",
            "..\\..\\evil.bat",
            "/etc/passwd",
            "\\Windows\\System32\\cmd.exe",
            "~/Documents/key",
            "C:\\Users\\test\\payload.exe",
            "bad\0name.txt",
            "bad\nname.txt"
        ]

        for name in maliciousNames {
            XCTAssertThrowsError(
                try ZmodemPathSanitizer.sanitizeFilename(name),
                "Expected rejection for '\(name)'"
            )
        }

        // Safe relative path reduces to basename only
        XCTAssertEqual(try ZmodemPathSanitizer.sanitizeFilename("exports/2026/report.csv"), "report.csv")
        XCTAssertEqual(try ZmodemPathSanitizer.sanitizeFilename("clean-file_1.tar.gz"), "clean-file_1.tar.gz")

        // End-to-end session must reject ZFILE with path traversal and write nothing
        let dstDir = try makeTempDirectory(name: "sec-\(UUID().uuidString)")
        defer { cleanup(dstDir) }

        let sentBack = ZmodemTestBox(Data())
        let receiver = ZmodemTransferSession(
            downloadDirectory: dstDir,
            onSendBytes: { chunk in sentBack.withValue { $0.append(chunk) } }
        )

        receiver.consumeIncomingBytes(ZmodemHeader(encoding: .hex, type: .zrqinit).encode())
        sentBack.withValue { $0.removeAll() }

        let zfileHeader = ZmodemHeader(encoding: .bin32, type: .zfile).encode()
        let evilInfo = ZmodemFileInfo(rawFilename: "../../.ssh/authorized_keys", fileSize: 16)
        let zfileSubpacket = ZmodemEscaping.encodeDataSubpacket(
            evilInfo.encodeSubpacketPayload(),
            end: .zcrcw,
            useCRC32: true
        )
        receiver.consumeIncomingBytes(zfileHeader + zfileSubpacket)

        guard case .failed(let msg) = receiver.currentProgress.phase else {
            XCTFail("Expected failed phase on path traversal, got \(receiver.currentProgress.phase)")
            return
        }
        XCTAssertTrue(msg.lowercased().contains("traversal"))
        XCTAssertEqual(sentBack.value, ZmodemConstants.cancelSequence)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dstDir.path), [])
    }

    func testMaxFileSizeEnforcementDeclaredAndStreaming() throws {
        let dstDir = try makeTempDirectory(name: "maxsize-\(UUID().uuidString)")
        defer { cleanup(dstDir) }

        let policy = ZmodemSecurityPolicy(maxFileSizeBytes: 100)

        // 1. Declared size exceeds maxFileSizeBytes
        let sentBack = ZmodemTestBox(Data())
        let receiver1 = ZmodemTransferSession(
            downloadDirectory: dstDir,
            securityPolicy: policy,
            onSendBytes: { chunk in sentBack.withValue { $0.append(chunk) } }
        )
        receiver1.consumeIncomingBytes(ZmodemHeader(encoding: .hex, type: .zrqinit).encode())
        sentBack.withValue { $0.removeAll() }
        let bigInfo = ZmodemFileInfo(rawFilename: "big.bin", fileSize: 101)
        receiver1.consumeIncomingBytes(
            ZmodemHeader(encoding: .bin32, type: .zfile).encode()
                + ZmodemEscaping.encodeDataSubpacket(bigInfo.encodeSubpacketPayload(), end: .zcrcw, useCRC32: true)
        )
        guard case .failed = receiver1.currentProgress.phase else {
            XCTFail("Expected failure when declared fileSize exceeds limit")
            return
        }
        XCTAssertEqual(sentBack.value, ZmodemConstants.cancelSequence)

        // 2. Sender lies in ZFILE (claims 10 bytes), then streams 150 bytes
        sentBack.withValue { $0.removeAll() }
        let receiver2 = ZmodemTransferSession(
            downloadDirectory: dstDir,
            securityPolicy: policy,
            onSendBytes: { chunk in sentBack.withValue { $0.append(chunk) } }
        )
        receiver2.consumeIncomingBytes(ZmodemHeader(encoding: .hex, type: .zrqinit).encode())
        sentBack.withValue { $0.removeAll() }
        let lyingInfo = ZmodemFileInfo(rawFilename: "bomb.bin", fileSize: 10)
        receiver2.consumeIncomingBytes(
            ZmodemHeader(encoding: .bin32, type: .zfile).encode()
                + ZmodemEscaping.encodeDataSubpacket(lyingInfo.encodeSubpacketPayload(), end: .zcrcw, useCRC32: true)
        )
        sentBack.withValue { $0.removeAll() }
        let oversizedChunk = Data(repeating: 0x41, count: 150)
        receiver2.consumeIncomingBytes(
            ZmodemHeader(encoding: .bin32, type: .zdata, position: 0).encode()
                + ZmodemEscaping.encodeDataSubpacket(oversizedChunk, end: .zcrce, useCRC32: true)
        )
        guard case .failed = receiver2.currentProgress.phase else {
            XCTFail("Expected failure when streamed bytes exceed maxFileSizeBytes")
            return
        }
        XCTAssertEqual(sentBack.value, ZmodemConstants.cancelSequence)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dstDir.appendingPathComponent("bomb.bin").path))
    }

    func testOverwriteSuffixSafetyNeverOverwritesExistingFiles() throws {
        let dstDir = try makeTempDirectory(name: "overwrite-\(UUID().uuidString)")
        defer { cleanup(dstDir) }

        let existing = dstDir.appendingPathComponent("report.txt")
        try Data("original-1".utf8).write(to: existing)

        let url1 = try ZmodemPathSanitizer.resolveUniqueDestinationURL(filename: "report.txt", in: dstDir)
        XCTAssertEqual(url1.lastPathComponent, "report (1).txt")
        try Data("original-2".utf8).write(to: url1)

        let url2 = try ZmodemPathSanitizer.resolveUniqueDestinationURL(filename: "report.txt", in: dstDir)
        XCTAssertEqual(url2.lastPathComponent, "report (2).txt")

        // Dotfile handling
        let dotfile = dstDir.appendingPathComponent(".env")
        try Data("SECRET=1".utf8).write(to: dotfile)
        let dotfileNext = try ZmodemPathSanitizer.resolveUniqueDestinationURL(filename: ".env", in: dstDir)
        XCTAssertEqual(dotfileNext.lastPathComponent, ".env (1)")

        // Original content preserved intact
        XCTAssertEqual(try Data(contentsOf: existing), Data("original-1".utf8))
    }

    // MARK: - 8. Cancel Abort Sequence (5x 0x18 + 5x 0x08) & Recovery

    func testCancelSequenceFormatAndSessionRecovery() throws {
        XCTAssertEqual(
            ZmodemConstants.cancelSequence,
            Data([0x18, 0x18, 0x18, 0x18, 0x18, 0x08, 0x08, 0x08, 0x08, 0x08])
        )

        let dstDir = try makeTempDirectory(name: "cancel-\(UUID().uuidString)")
        defer { cleanup(dstDir) }

        let sentOut = ZmodemTestBox(Data())
        let receiver = ZmodemTransferSession(
            downloadDirectory: dstDir,
            onSendBytes: { chunk in sentOut.withValue { $0.append(chunk) } }
        )

        // Start a receive transfer, then cancel locally
        receiver.consumeIncomingBytes(ZmodemHeader(encoding: .hex, type: .zrqinit).encode())
        XCTAssertTrue(receiver.isActive)
        sentOut.withValue { $0.removeAll() }
        receiver.cancel()
        XCTAssertEqual(sentOut.value, ZmodemConstants.cancelSequence)
        XCTAssertEqual(receiver.currentProgress.phase, .cancelled)
        XCTAssertFalse(receiver.isActive)

        // Start another receive transfer, then receive remote cancel sequence + trailing shell output
        receiver.consumeIncomingBytes(ZmodemHeader(encoding: .hex, type: .zrqinit).encode())
        XCTAssertTrue(receiver.isActive)
        let postCancelPrompt = Data("aborted\r\n$ ".utf8)
        let passthrough = receiver.consumeIncomingBytes(ZmodemConstants.cancelSequence + postCancelPrompt)
        XCTAssertEqual(receiver.currentProgress.phase, .cancelled)
        XCTAssertFalse(receiver.isActive)
        XCTAssertEqual(passthrough, postCancelPrompt)

        // Verify split cancel sequence (5x CAN in packet 1, 5x BS + text in packet 2) suppresses BS cleanly
        receiver.consumeIncomingBytes(ZmodemHeader(encoding: .hex, type: .zrqinit).encode())
        XCTAssertTrue(receiver.isActive)
        let p1 = receiver.consumeIncomingBytes(Data(repeating: 0x18, count: 5))
        let p2 = receiver.consumeIncomingBytes(Data(repeating: 0x08, count: 5) + postCancelPrompt)
        XCTAssertEqual(p1, Data())
        XCTAssertEqual(p2, postCancelPrompt)
        XCTAssertEqual(receiver.currentProgress.phase, .cancelled)
        XCTAssertFalse(receiver.isActive)
    }

    // MARK: - 9. Corrupted & Partial Stream Resilience

    func testCorruptedAndOversizedStreamResilience() {
        var decoder = ZmodemFrameDecoder(maxSubpacketBytes: 1024)

        // 1. Bad hex digit & bad CRC in ZHEX header recover cleanly for next valid header
        let garbageHex = Data("**\u{18}B00zzzz00000000\r\n".utf8)
        let badCRCHex = Data("**\u{18}B0000000000ffff\r\n".utf8)
        let validHeader = ZmodemHeader(encoding: .hex, type: .zrinit, bufferSize: 0, capabilities: [.canFC32])
        let events = decoder.consume(garbageHex + badCRCHex + validHeader.encode())
        XCTAssertTrue(events.contains(where: {
            if case .error = $0 { return true }
            return false
        }))
        XCTAssertEqual(events.last, .header(validHeader))

        // 2. Unterminated oversized subpacket trips subpacketTooLarge and resets cleanly
        decoder.expectDataSubpacket(useCRC32: true)
        let giant = Data(repeating: 0x42, count: 2048)
        let subEvents = decoder.consume(giant + validHeader.encode())
        XCTAssertTrue(subEvents.contains(.error(.subpacketTooLarge(1025))))
        XCTAssertEqual(subEvents.last, .header(validHeader))
    }
}
