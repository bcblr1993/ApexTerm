import XCTest
import AppKit
import SwiftUI
import Darwin
import os
@testable import ApexCore
@testable import ApexSSH
@testable import ApexTerminal
@testable import ApexUI

final class V32TerminalReflowAndShellTests: XCTestCase {

    // MARK: - Helpers

    private func withSavedPasteboard(_ body: (NSPasteboard) throws -> Void) rethrows {
        let pasteboard = NSPasteboard.general
        let savedItems = (pasteboard.pasteboardItems ?? []).map { original in
            let copy = NSPasteboardItem()
            for type in original.types {
                if let data = original.data(forType: type) {
                    copy.setData(data, forType: type)
                }
            }
            return copy
        }
        defer {
            pasteboard.clearContents()
            pasteboard.writeObjects(savedItems)
        }
        try body(pasteboard)
    }

    private func runPTYCommand(executable: String, argv: [String], env: [String: String], input: String) throws -> String {
        var master: Int32 = 0
        var win = winsize(ws_row: 24, ws_col: 120, ws_xpixel: 0, ws_ypixel: 0)
        let cExe = strdup(executable)
        let cArgv = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: argv.count + 1)
        for (i, arg) in argv.enumerated() { cArgv[i] = strdup(arg) }
        cArgv[argv.count] = nil
        let envPairs = env.map { "\($0.key)=\($0.value)" }
        let cEnvp = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: envPairs.count + 1)
        for (i, item) in envPairs.enumerated() { cEnvp[i] = strdup(item) }
        cEnvp[envPairs.count] = nil

        defer {
            if let cExe { free(cExe) }
            for i in 0..<argv.count { if let p = cArgv[i] { free(p) } }
            cArgv.deallocate()
            for i in 0..<envPairs.count { if let p = cEnvp[i] { free(p) } }
            cEnvp.deallocate()
        }

        let pid = forkpty(&master, nil, nil, &win)
        if pid == 0 {
            if let cExe { execve(cExe, cArgv, cEnvp) }
            _exit(127)
        }
        XCTAssertGreaterThan(pid, 0)
        defer { close(master) }

        var collected = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        // Wait for the interactive shell to print its initial prompt and enter line-editing (~ICANON)
        // so single-line payloads > MAX_CANON (1024 bytes on macOS PTYs) are never truncated.
        let startupDeadline = Date().addingTimeInterval(1.0)
        while Date() < startupDeadline {
            var pfd = pollfd(fd: master, events: Int16(POLLIN), revents: 0)
            if poll(&pfd, 1, 40) > 0 {
                let n = read(master, &buf, buf.count)
                if n > 0 {
                    collected.append(contentsOf: buf[0..<n])
                    var tios = termios()
                    if tcgetattr(master, &tios) == 0 && (tios.c_lflag & tcflag_t(ICANON)) == 0 {
                        break
                    }
                } else {
                    break
                }
            } else {
                var tios = termios()
                if tcgetattr(master, &tios) == 0 && (tios.c_lflag & tcflag_t(ICANON)) == 0 && !collected.isEmpty {
                    break
                }
            }
        }
        usleep(30_000)

        // Write input in small chunks while draining PTY echo to avoid kernel input buffer overflow.
        let payload = Array(input.utf8)
        var offset = 0
        while offset < payload.count {
            let chunkEnd = min(offset + 256, payload.count)
            _ = payload[offset..<chunkEnd].withUnsafeBytes { ptr in
                write(master, ptr.baseAddress, ptr.count)
            }
            offset = chunkEnd
            var pfd = pollfd(fd: master, events: Int16(POLLIN), revents: 0)
            if poll(&pfd, 1, 15) > 0 {
                let n = read(master, &buf, buf.count)
                if n > 0 {
                    collected.append(contentsOf: buf[0..<n])
                }
            }
        }

        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            var pfd = pollfd(fd: master, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, 120)
            if ready > 0 {
                let n = read(master, &buf, buf.count)
                if n > 0 {
                    collected.append(contentsOf: buf[0..<n])
                } else {
                    break
                }
            } else if ready == 0 {
                var status: Int32 = 0
                if waitpid(pid, &status, WNOHANG) > 0 {
                    break
                }
            } else {
                break
            }
        }
        var status: Int32 = 0
        if waitpid(pid, &status, WNOHANG) == 0 {
            // Interactive shells ignore SIGTERM; send SIGHUP then SIGKILL fallback so waitpid cannot deadlock.
            _ = kill(pid, SIGHUP)
            usleep(100_000)
            if waitpid(pid, &status, WNOHANG) == 0 {
                _ = kill(pid, SIGKILL)
            }
            _ = waitpid(pid, &status, 0)
        }
        return String(decoding: collected, as: UTF8.self)
    }

    // MARK: - TC-V32-01: Soft Wrap vs Hard Newline Lossless Copy

    @MainActor
    func testTC_V32_01_SoftWrapVsHardNewlineLosslessCopy() throws {
        let buffer = TerminalRingBuffer(maxLines: 100)
        buffer.setDimensions(columns: 10, rows: 10)
        buffer.appendStream("1234567890abcdef\r\nline2\r\n\u{1B}[32mABCDEFGHIJKLMN\u{1B}[0m\r\n")

        // Line 0: "1234567890" (soft-wrapped), Line 1: "abcdef" (hard), Line 2: "line2" (hard),
        // Line 3: "ABCDEFGHIJ" (soft-wrapped), Line 4: "KLMN" (hard)
        XCTAssertTrue(buffer.isLineSoftWrapped(at: 0))
        XCTAssertFalse(buffer.isLineSoftWrapped(at: 1))
        XCTAssertFalse(buffer.isLineSoftWrapped(at: 2))
        XCTAssertTrue(buffer.isLineSoftWrapped(at: 3))
        XCTAssertFalse(buffer.isLineSoftWrapped(at: 4))

        let extracted = buffer.extractSelectionText(startLine: 0, startColumn: 0, endLine: 4, endColumn: 4)
        XCTAssertEqual(extracted, "1234567890abcdef\nline2\nABCDEFGHIJKLMN")

        let partial = buffer.extractSelectionText(startLine: 0, startColumn: 5, endLine: 1, endColumn: 3)
        XCTAssertEqual(partial, "67890abc")

        // NativeTerminalView selection copy strips soft-wrap pseudo-\n while keeping real \n
        let terminal = NativeTerminalView()
        terminal.ringBuffer = buffer
        terminal.refresh()

        let rendered = try XCTUnwrap(terminal.textStorage?.string)
        XCTAssertEqual(rendered, "1234567890\nabcdef\nline2\nABCDEFGHIJ\nKLMN\n")

        withSavedPasteboard { pb in
            pb.clearContents()
            let nsRendered = rendered as NSString
            let selectRange = NSRange(location: 0, length: nsRendered.length - 1) // exclude trailing \n
            terminal.setSelectedRange(selectRange)
            XCTAssertTrue(terminal.copySelectionToPasteboardIfAny())
            XCTAssertEqual(pb.string(forType: .string), "1234567890abcdef\nline2\nABCDEFGHIJKLMN")
        }
    }

    // MARK: - TC-V32-02: Wide->Narrow & Narrow->Wide Reflow + ShellIntegrationTracker Sync

    func testTC_V32_02_WideToNarrowAndNarrowToWideReflowWithShellIntegrationSync() throws {
        let buffer = TerminalRingBuffer(maxLines: 200)
        buffer.setDimensions(columns: 40, rows: 20)

        // Command 0: prompt on line 0, 24-char output on line 1, finished before prompt on line 2
        buffer.appendStream("\u{1B}]133;A\u{07}$ \u{1B}]133;B\u{07}echo test\u{1B}]133;C\u{07}\r\n")
        buffer.appendStream("0123456789ABCDEFGHIJKLMN\r\n")
        buffer.appendStream("\u{1B}]133;D;0\u{07}")

        // Command 1: prompt + CJK + active wrapped line
        buffer.appendStream("\u{1B}]133;A\u{07}$ \u{1B}]133;B\u{07}check\u{1B}]133;C\u{07}\r\n")
        buffer.appendStream("\u{1B}[32m你好世界AB\u{1B}[0m\r\n")
        buffer.appendStream("\u{1B}]133;D;2\u{07}\u{1B}]133;A\u{07}$ prompt-typing-now")

        XCTAssertEqual(buffer.committedLineCount, 4)
        XCTAssertEqual(buffer.shellIntegration.allPromptLines(), [0, 2, 4])

        // Narrow to 10 columns:
        // Line 0 ("$ echo test", 11 chars) -> 2 lines (0, 1)
        // Line 1 ("0123456789ABCDEFGHIJKLMN", 24 chars) -> 3 lines (2, 3, 4)
        // Line 2 ("$ check", 7 chars) -> 1 line (5)
        // Line 3 ("你好世界AB", 10 cols) -> 1 line (6)
        // Active ("$ prompt-typing-now", 19 chars) -> committed "$ prompt-t" (7) + active "yping-now"
        buffer.setDimensions(columns: 10, rows: 20)

        XCTAssertEqual(buffer.committedLineCount, 8)
        XCTAssertTrue(buffer.isLineSoftWrapped(at: 0))
        XCTAssertFalse(buffer.isLineSoftWrapped(at: 1))
        XCTAssertTrue(buffer.isLineSoftWrapped(at: 2))
        XCTAssertTrue(buffer.isLineSoftWrapped(at: 3))
        XCTAssertFalse(buffer.isLineSoftWrapped(at: 4))
        XCTAssertTrue(buffer.isLineSoftWrapped(at: 7))
        XCTAssertEqual(buffer.currentActiveLine, "yping-now")

        // ShellIntegrationTracker prompt lines & records remapped cleanly
        XCTAssertEqual(buffer.shellIntegration.allPromptLines(), [0, 5, 7])
        let records = buffer.shellIntegration.allRecords()
        XCTAssertEqual(records.count, 2)
        XCTAssertEqual(records[0].promptStartLine, 0)
        XCTAssertEqual(records[0].outputStartLine, 2)
        XCTAssertEqual(records[0].outputEndLine, 5)
        XCTAssertEqual(buffer.extractOSC133CommandOutput(for: records[0]), "0123456789ABCDEFGHIJKLMN")
        XCTAssertEqual(buffer.extractLastOSC133CommandOutput(), "你好世界AB")

        // Narrow further to 5 columns to verify wide CJK boundary wrapping without splitting
        buffer.setDimensions(columns: 5, rows: 20)
        let linesAt5 = buffer.allLines()
        XCTAssertTrue(linesAt5.contains(where: { $0.contains("你好") }))
        XCTAssertTrue(linesAt5.contains(where: { $0.contains("世界A") }))

        // Widen back to 80 columns: all soft wraps coalesce back to original logical lines
        buffer.setDimensions(columns: 80, rows: 20)
        XCTAssertEqual(buffer.committedLineCount, 4)
        XCTAssertEqual(buffer.currentActiveLine, "$ prompt-typing-now")
        XCTAssertEqual(buffer.shellIntegration.allPromptLines(), [0, 2, 4])
        XCTAssertEqual(buffer.extractOSC133CommandOutput(for: buffer.shellIntegration.allRecords()[0]), "0123456789ABCDEFGHIJKLMN")
        XCTAssertEqual(buffer.extractLastOSC133CommandOutput(), "你好世界AB")

        // Alternate screen keeps truncation semantics without reflowing scrollback
        buffer.appendStream("\u{1B}[?1049h\u{1B}[1;1H1234567890")
        buffer.setDimensions(columns: 5, rows: 4)
        XCTAssertEqual(buffer.screenLines?.first, "12345")
    }

    // MARK: - TC-V32-03: Bulk Write & Reflow Performance + Memory Bounds

    func testTC_V32_03_BulkWriteAndReflowPerformanceAndMemoryBounds() {
        let maxLines = 10_000
        let buffer = TerminalRingBuffer(maxLines: maxLines)
        buffer.setDimensions(columns: 120, rows: 40)

        let totalLines = 20_000
        let sample = "2026-12-01T10:00:00Z [INFO] worker-node-08 status=OK latency=1.2ms payload=abcdefghijklmnopqrstuvwxyz\n"
        var batch = ""
        batch.reserveCapacity(sample.utf8.count * 1000)
        for _ in 0..<1000 { batch += sample }

        let writeStart = CFAbsoluteTimeGetCurrent()
        for _ in 0..<(totalLines / 1000) {
            buffer.appendStream(batch)
        }
        let writeElapsed = CFAbsoluteTimeGetCurrent() - writeStart

        XCTAssertEqual(buffer.committedLineCount, maxLines)
        XCTAssertEqual(buffer.totalCommittedCount, Int64(totalLines))
        XCTAssertLessThan(writeElapsed, 1.0, "20k line write with soft-wrap metadata must stay sub-second (actual: \(writeElapsed)s)")

        let reflowStart = CFAbsoluteTimeGetCurrent()
        buffer.setDimensions(columns: 50, rows: 40)
        buffer.setDimensions(columns: 120, rows: 40)
        let reflowElapsed = CFAbsoluteTimeGetCurrent() - reflowStart

        XCTAssertLessThanOrEqual(buffer.committedLineCount, maxLines)
        XCTAssertLessThan(reflowElapsed, 1.5, "Two full 10k-line reflows should complete swiftly (actual: \(reflowElapsed)s)")

        buffer.clear()
        XCTAssertEqual(buffer.committedLineCount, 0)
        XCTAssertEqual(buffer.nonEmptyBackingSlotCount, 0)
    }

    // MARK: - TC-V32-04: Local bash/zsh/fish Auto Shell Integration & Cleanup

    func testTC_V32_04_LocalShellIntegrationPlansAndChainedHooks() throws {
        // 1. Bash plan uses --rcfile + non-login argv[0], preserves PROMPT_COMMAND, and cleans up temp dir
        let bashPlan = LocalTerminalSession.prepareShellIntegration(
            shellPath: "/bin/bash",
            baseEnvironment: ["HOME": NSHomeDirectory()],
            homeDirectory: NSHomeDirectory(),
            enabled: true
        )
        defer { if let dir = bashPlan.tempDirectory { try? FileManager.default.removeItem(at: dir) } }
        XCTAssertEqual(bashPlan.shellKind, .bash)
        XCTAssertEqual(bashPlan.argv.first, "bash")
        XCTAssertTrue(bashPlan.argv.contains("--rcfile"))
        let rcDir = try XCTUnwrap(bashPlan.tempDirectory)
        let rcText = try String(contentsOf: rcDir.appendingPathComponent("apexterm.bashrc"), encoding: .utf8)
        XCTAssertTrue(rcText.contains(".bashrc"))
        XCTAssertTrue(rcText.contains("PROMPT_COMMAND"))
        XCTAssertTrue(rcText.contains("133;A"))

        // 2. Zsh plan uses ZDOTDIR proxy and chains precmd_functions / preexec_functions
        let zshPlan = LocalTerminalSession.prepareShellIntegration(
            shellPath: "/bin/zsh",
            baseEnvironment: ["HOME": NSHomeDirectory(), "ZDOTDIR": "/custom/zdot"],
            homeDirectory: NSHomeDirectory(),
            enabled: true
        )
        defer { if let dir = zshPlan.tempDirectory { try? FileManager.default.removeItem(at: dir) } }
        XCTAssertEqual(zshPlan.shellKind, .zsh)
        XCTAssertEqual(zshPlan.argv, ["-zsh"])
        XCTAssertEqual(zshPlan.environment["APEX_ORIG_ZDOTDIR"], "/custom/zdot")
        XCTAssertEqual(zshPlan.environment["ZDOTDIR"], zshPlan.tempDirectory?.path)
        let zshDir = try XCTUnwrap(zshPlan.tempDirectory)
        for file in [".zshenv", ".zprofile", ".zshrc", ".zlogin"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: zshDir.appendingPathComponent(file).path))
        }
        let zshrcText = try String(contentsOf: zshDir.appendingPathComponent(".zshrc"), encoding: .utf8)
        XCTAssertTrue(zshrcText.contains("add-zsh-hook"))
        XCTAssertTrue(zshrcText.contains("precmd_functions"))

        // 3. Fish plan prepends XDG_DATA_DIRS with vendor_conf.d
        let fishPlan = LocalTerminalSession.prepareShellIntegration(
            shellPath: "/opt/homebrew/bin/fish",
            baseEnvironment: ["XDG_DATA_DIRS": "/usr/local/share"],
            homeDirectory: NSHomeDirectory(),
            enabled: true
        )
        defer { if let dir = fishPlan.tempDirectory { try? FileManager.default.removeItem(at: dir) } }
        XCTAssertEqual(fishPlan.shellKind, .fish)
        XCTAssertTrue(fishPlan.environment["XDG_DATA_DIRS"]?.hasPrefix(fishPlan.tempDirectory?.path ?? "") == true)
        let fishScript = try XCTUnwrap(fishPlan.tempDirectory?.appendingPathComponent("fish/vendor_conf.d/apexterm_shell_integration.fish"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fishScript.path))

        // 4. Unsupported shells or disabled autoShellIntegration skip temp dir creation
        let shPlan = LocalTerminalSession.prepareShellIntegration(
            shellPath: "/bin/sh",
            baseEnvironment: [:],
            homeDirectory: NSHomeDirectory(),
            enabled: true
        )
        XCTAssertEqual(shPlan.shellKind, .other)
        XCTAssertNil(shPlan.tempDirectory)

        let disabledPlan = LocalTerminalSession.prepareShellIntegration(
            shellPath: "/bin/zsh",
            baseEnvironment: [:],
            homeDirectory: NSHomeDirectory(),
            enabled: false
        )
        XCTAssertNil(disabledPlan.tempDirectory)

        // 5. Real Bash PTY execution verifies chained PROMPT_COMMAND + OSC 133 + OSC 7
        let customHome = FileManager.default.temporaryDirectory.appendingPathComponent("apex-fake-home-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: customHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: customHome) }
        try "PROMPT_COMMAND='echo USER_BASH_HOOK_OK'\n".write(
            to: customHome.appendingPathComponent(".bashrc"),
            atomically: true,
            encoding: .utf8
        )
        let realBashPlan = LocalTerminalSession.prepareShellIntegration(
            shellPath: "/bin/bash",
            baseEnvironment: ["HOME": customHome.path, "TERM": "xterm-256color", "PATH": "/usr/bin:/bin"],
            homeDirectory: customHome.path,
            enabled: true
        )
        defer { if let dir = realBashPlan.tempDirectory { try? FileManager.default.removeItem(at: dir) } }
        let bashOut = try runPTYCommand(
            executable: "/bin/bash",
            argv: realBashPlan.argv,
            env: realBashPlan.environment,
            input: "false\necho BASH_DONE\nexit\n"
        )
        XCTAssertTrue(bashOut.contains("USER_BASH_HOOK_OK"), "Existing PROMPT_COMMAND must remain chained: \(bashOut)")
        XCTAssertTrue(bashOut.contains("\u{1B}]133;A\u{07}"))
        XCTAssertTrue(bashOut.contains("\u{1B}]133;C;"))
        XCTAssertTrue(bashOut.contains("\u{1B}]133;D;1\u{07}"))
        XCTAssertTrue(bashOut.contains("\u{1B}]7;file://"))

        // 6. Real Zsh PTY execution verifies chained precmd_functions + ZDOTDIR restoration + OSC 133
        try "my_precmd() { echo USER_ZSH_PRECMD_OK; }\nprecmd_functions+=(my_precmd)\n".write(
            to: customHome.appendingPathComponent(".zshrc"),
            atomically: true,
            encoding: .utf8
        )
        let realZshPlan = LocalTerminalSession.prepareShellIntegration(
            shellPath: "/bin/zsh",
            baseEnvironment: ["HOME": customHome.path, "TERM": "xterm-256color", "PATH": "/usr/bin:/bin"],
            homeDirectory: customHome.path,
            enabled: true
        )
        defer { if let dir = realZshPlan.tempDirectory { try? FileManager.default.removeItem(at: dir) } }
        let zshOut = try runPTYCommand(
            executable: "/bin/zsh",
            argv: realZshPlan.argv,
            env: realZshPlan.environment,
            input: "false\necho ZDOT_NOW=${ZDOTDIR:-UNSET}\nexit\n"
        )
        XCTAssertTrue(zshOut.contains("USER_ZSH_PRECMD_OK"), "Existing precmd_functions must remain chained: \(zshOut)")
        XCTAssertTrue(zshOut.contains("ZDOT_NOW=UNSET"), "ZDOTDIR must restore cleanly after startup: \(zshOut)")
        XCTAssertTrue(zshOut.contains("\u{1B}]133;A\u{07}"))
        XCTAssertTrue(zshOut.contains("\u{1B}]133;D;1\u{07}"))
    }

    // MARK: - TC-V32-05: Remote In-Memory Shell Integration & Non-POSIX Safe Skip

    func testTC_V32_05_RemoteInMemoryShellIntegrationAndSafeSkips() throws {
        // Supported shells produce in-memory one-liners with no temp file writes
        for shell in ["/bin/bash", "/bin/zsh", "/usr/bin/fish", "bash", "zsh", "fish"] {
            let cmd = SessionStartupHelper.buildRemoteShellIntegrationCommand(shell: shell)
            XCTAssertNotNil(cmd, "Expected shell integration for \(shell)")
            XCTAssertFalse(cmd!.contains("mktemp"))
            XCTAssertFalse(cmd!.contains("/tmp/"))
            XCTAssertTrue(cmd!.contains("133;A"))
            XCTAssertTrue(cmd!.contains("133;C"))
            XCTAssertTrue(cmd!.contains("133;D"))
        }

        // Non-POSIX appliances, restricted shells, csh, unknown, or disabled skip cleanly
        for unsupported in ["/bin/csh", "/bin/tcsh", "/bin/rbash", "/bin/sh", "/bin/dash", "cisco-ios", "switch", "nologin", "", nil] {
            XCTAssertNil(
                SessionStartupHelper.buildRemoteShellIntegrationCommand(shell: unsupported),
                "Must skip unsupported shell: \(unsupported ?? "nil")"
            )
        }
        XCTAssertNil(SessionStartupHelper.buildRemoteShellIntegrationCommand(shell: "/bin/bash", enabled: false))
        XCTAssertNil(SessionStartupHelper.buildRemoteShellIntegrationCommand(shell: "/bin/zsh", isInteractive: false))
        XCTAssertNil(SessionStartupHelper.buildRemoteShellIntegrationCommand(shell: "/bin/bash", isRestrictedOrNonPOSIX: true))

        // Execute remote bash one-liner inside an interactive bash PTY with pre-existing PROMPT_COMMAND
        let bashSnippet = try XCTUnwrap(SessionStartupHelper.buildRemoteShellIntegrationCommand(shell: "/bin/bash"))
        let bashOut = try runPTYCommand(
            executable: "/bin/bash",
            argv: ["bash", "--norc", "-i"],
            env: ["TERM": "xterm-256color", "PATH": "/usr/bin:/bin"],
            input: "PROMPT_COMMAND='echo REMOTE_USER_HOOK'\n\(bashSnippet)\nfalse\necho REMOTE_BASH_OK\nexit\n"
        )
        XCTAssertTrue(bashOut.contains("REMOTE_USER_HOOK"))
        XCTAssertTrue(bashOut.contains("\u{1B}]133;D;1\u{07}"))
        XCTAssertTrue(bashOut.contains("\u{1B}]133;A\u{07}"))
    }

    // MARK: - TC-V32-12: Multiline Paste Detection & Transformation

    @MainActor
    func testTC_V32_12_MultilinePasteGuardAndTransformations() throws {
        // Pure helper assertions
        let singleWithTrailing = PasteSafetyHelper.analyze("ls -la\n")
        XCTAssertTrue(singleWithTrailing.hasNewlines)
        XCTAssertTrue(singleWithTrailing.hasTrailingNewline)
        XCTAssertFalse(singleWithTrailing.isMultiline)
        XCTAssertFalse(singleWithTrailing.shouldConfirm(multilineGuardEnabled: true, prodGuardEnabled: true, isProductionEnvironment: false))

        let multiline = PasteSafetyHelper.analyze("echo step1\necho step2\n")
        XCTAssertTrue(multiline.isMultiline)
        XCTAssertTrue(multiline.hasTrailingNewline)
        XCTAssertEqual(multiline.lineCount, 2)
        XCTAssertTrue(multiline.shouldConfirm(multilineGuardEnabled: true, prodGuardEnabled: true, isProductionEnvironment: false))
        XCTAssertFalse(multiline.shouldConfirm(multilineGuardEnabled: false, prodGuardEnabled: true, isProductionEnvironment: false))

        XCTAssertEqual(PasteSafetyHelper.strippingTrailingNewlines("a\nb\r\n\n"), "a\nb")
        XCTAssertEqual(PasteSafetyHelper.flatteningToSingleLine("docker run \\\n  --rm alpine\n"), "docker run --rm alpine")

        // NativeTerminalView interactive paste confirmation choices
        withSavedPasteboard { pb in
            pb.clearContents()
            pb.setString("echo one\necho two\n", forType: .string)

            let view = NativeTerminalView()
            view.multilinePasteGuardEnabled = true
            view.isProductionEnvironment = false
            var sent: [String] = []
            view.onInput = { sent.append(String(decoding: $0, as: UTF8.self)) }

            view.pasteConfirmationHandler = { _ in .stripTrailingNewlines }
            XCTAssertTrue(view.pasteFromClipboard())
            XCTAssertEqual(sent.last, "echo one\recho two")

            view.pasteConfirmationHandler = { _ in .flattenToSingleLine }
            XCTAssertTrue(view.pasteFromClipboard())
            XCTAssertEqual(sent.last, "echo one echo two")

            view.pasteConfirmationHandler = { _ in .pasteAsIs }
            XCTAssertTrue(view.pasteFromClipboard())
            XCTAssertEqual(sent.last, "echo one\recho two\r")

            let countBeforeCancel = sent.count
            view.pasteConfirmationHandler = { _ in .cancel }
            XCTAssertFalse(view.pasteFromClipboard())
            XCTAssertEqual(sent.count, countBeforeCancel)
        }
    }

    // MARK: - TC-V32-13: Production High-Risk Paste Guardrails

    @MainActor
    func testTC_V32_13_ProductionDangerousPasteGuardrails() throws {
        let dangerousSamples = [
            "rm -rf /var/lib/data",
            "sudo mkfs.ext4 /dev/nvme0n1",
            "dd if=/dev/zero of=/dev/sda bs=1M",
            "shutdown -h now",
            "reboot",
            "poweroff",
            "chmod -R 777 /etc",
            "iptables -F",
            "DROP DATABASE production;",
            "DROP TABLE orders;",
            ":(){ :|:& };:"
        ]
        for sample in dangerousSamples {
            let analysis = PasteSafetyHelper.analyze(sample)
            XCTAssertTrue(analysis.hasDangerousCommand, "Expected danger detection for: \(sample)")
            XCTAssertTrue(
                analysis.shouldConfirm(multilineGuardEnabled: false, prodGuardEnabled: true, isProductionEnvironment: true),
                "Expected [PROD] confirmation for: \(sample)"
            )
            XCTAssertFalse(
                analysis.shouldConfirm(multilineGuardEnabled: true, prodGuardEnabled: false, isProductionEnvironment: true),
                "Disabling prodPasteGuardEnabled must bypass single-line prod prompt"
            )
        }

        // Safe single-line command without trailing newline passes cleanly in [PROD]
        let safeNoNewline = PasteSafetyHelper.analyze("kubectl get pods -n prod")
        XCTAssertFalse(safeNoNewline.hasDangerousCommand)
        XCTAssertFalse(safeNoNewline.shouldConfirm(multilineGuardEnabled: true, prodGuardEnabled: true, isProductionEnvironment: true))

        // Safe single-line command WITH trailing newline triggers confirmation in [PROD] due to auto-exec risk
        let safeWithNewline = PasteSafetyHelper.analyze("systemctl restart nginx\n")
        XCTAssertTrue(safeWithNewline.shouldConfirm(multilineGuardEnabled: true, prodGuardEnabled: true, isProductionEnvironment: true))

        withSavedPasteboard { pb in
            pb.clearContents()
            pb.setString("rm -rf /tmp/release-cache\n", forType: .string)

            let view = NativeTerminalView()
            view.isProductionEnvironment = true
            view.prodPasteGuardEnabled = true
            var sent: [String] = []
            view.onInput = { sent.append(String(decoding: $0, as: UTF8.self)) }

            var capturedAnalysis: PasteSafetyAnalysis?
            view.pasteConfirmationHandler = { analysis in
                capturedAnalysis = analysis
                return .cancel
            }
            XCTAssertFalse(view.pasteFromClipboard())
            XCTAssertTrue(capturedAnalysis?.hasDangerousCommand == true)
            XCTAssertTrue(sent.isEmpty)

            view.pasteConfirmationHandler = { _ in .stripTrailingNewlines }
            XCTAssertTrue(view.pasteFromClipboard())
            XCTAssertEqual(sent, ["rm -rf /tmp/release-cache"])
        }
    }

    // MARK: - Wave 1 Cross-Module Settings & Session Glue

    @MainActor
    func testTC_V32_Wave1_CrossModuleSettingsAndSessionGlue() async throws {
        let settings = AppSettings.shared
        let prevShell = settings.autoShellIntegrationEnabled
        let prevMulti = settings.multilinePasteGuardEnabled
        let prevProd = settings.prodPasteGuardEnabled
        defer {
            settings.autoShellIntegrationEnabled = prevShell
            settings.multilinePasteGuardEnabled = prevMulti
            settings.prodPasteGuardEnabled = prevProd
        }

        // 1. Global AppSettings.autoShellIntegrationEnabled + Session.shellIntegrationEnabled precedence
        settings.autoShellIntegrationEnabled = false
        XCTAssertFalse(AppSettings.isAutoShellIntegrationEnabledSync)

        let inheritLocal = SSHClientFactory.makeClient(for: Session.local()) as? LocalTerminalSession
        XCTAssertEqual(inheritLocal?.autoShellIntegration, false)

        let inheritRemote = SSHClientFactory.makeClient(
            for: Session(name: "ssh-inherit", host: "198.51.100.30", username: "ops", tmuxSessionName: "ops_main")
        ) as? NativeSSHSession
        XCTAssertEqual(inheritRemote?.isShellIntegrationEnabled, false)
        XCTAssertEqual(inheritRemote?.tmuxSessionName, "ops_main")
        XCTAssertNil(inheritRemote?.remoteShellIntegrationCommand(forRemoteShell: "/bin/zsh"))

        // Per-session true overrides global false
        let forceEnableSession = Session(
            name: "ssh-force-on",
            host: "198.51.100.31",
            username: "ops",
            shellIntegrationEnabled: true
        )
        let forceOnRemote = NativeSSHSession(session: forceEnableSession)
        XCTAssertTrue(forceOnRemote.isShellIntegrationEnabled)
        XCTAssertNotNil(forceOnRemote.remoteShellIntegrationCommand(forRemoteShell: "/bin/bash"))
        XCTAssertNil(forceOnRemote.remoteShellIntegrationCommand(forRemoteShell: "/bin/csh"))

        // Global true + per-session false disables integration for local; remote SSH never auto-writes scripts to PTY
        settings.autoShellIntegrationEnabled = true
        XCTAssertTrue(AppSettings.isAutoShellIntegrationEnabledSync)
        XCTAssertEqual(inheritLocal?.autoShellIntegration, true)
        XCTAssertEqual(inheritRemote?.isShellIntegrationEnabled, true)
        XCTAssertNotNil(inheritRemote?.remoteShellIntegrationCommand(forRemoteShell: "/bin/zsh"))

        if let inheritRemote {
            let postConnectBytes = OSAllocatedUnfairLock<[Data]>(initialState: [])
            let attempt = inheritRemote.simulateConnectedAttemptForTesting()
            let task = inheritRemote.schedulePostConnectShellIntegration(
                attemptId: attempt,
                delayNanoseconds: 0,
                environmentProbe: {
                    NativeSSHSession.RemoteShellEnvironment(homeDirectory: "/home/ops", shellPath: "/bin/zsh")
                },
                injectSink: { data in
                    postConnectBytes.withLock { $0.append(data) }
                }
            )
            await task.value
            XCTAssertTrue(postConnectBytes.withLock { $0.isEmpty }, "Remote SSH post-connect hook must never write scripts into PTY")
            XCTAssertFalse(inheritRemote.didInjectShellIntegrationForAttemptForTesting)
        }

        var forceOffLocal = Session.local()
        forceOffLocal.shellIntegrationEnabled = false
        let localForceOff = LocalTerminalSession(session: forceOffLocal)
        XCTAssertFalse(localForceOff.autoShellIntegration)

        // 2. Remote shell environment parser filters MOTD banners and preserves home + shell
        let parsed = NativeSSHSession.parseRemoteShellEnvironment("Welcome to Ubuntu\n/home/deploy\t/usr/bin/fish\n")
        XCTAssertEqual(parsed, NativeSSHSession.RemoteShellEnvironment(homeDirectory: "/home/deploy", shellPath: "/usr/bin/fish"))
        XCTAssertEqual(
            NativeSSHSession.parseRemoteShellEnvironment("% Invalid input detected\n"),
            NativeSSHSession.RemoteShellEnvironment(homeDirectory: nil, shellPath: nil)
        )

        // 3. TerminalTabItem.applySessionUpdate propagates shellIntegrationEnabled & tmuxSessionName
        let baseSession = Session(name: "NodeA", host: "198.51.100.40", username: "ops", environmentTier: .dev)
        let nativeClient = NativeSSHSession(session: baseSession)
        let tab = TerminalTabItem(session: baseSession, sshClient: nativeClient)
        var updatedSession = baseSession
        updatedSession.environmentTier = .prod
        updatedSession.shellIntegrationEnabled = false
        updatedSession.tmuxSessionName = "prod_attach"
        tab.applySessionUpdate(updatedSession)
        XCTAssertEqual(tab.panes.first?.session.environmentTier, .prod)
        XCTAssertFalse(nativeClient.isShellIntegrationEnabled)
        XCTAssertEqual(nativeClient.tmuxSessionName, "prod_attach")
        tab.tearDown()

        // 4. WorkspaceView binds paste guardrails and [PROD] tier to TerminalRepresentable
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let workspaceSource = try String(
            contentsOf: repoRoot.appendingPathComponent("Sources/ApexUI/Workspace/WorkspaceView.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(workspaceSource.contains("multilinePasteGuardEnabled: themeSettings.multilinePasteGuardEnabled"))
        XCTAssertTrue(workspaceSource.contains("prodPasteGuardEnabled: themeSettings.prodPasteGuardEnabled"))
        XCTAssertTrue(workspaceSource.contains("isProductionEnvironment: pane.session.environmentTier == .prod"))
    }

    // MARK: - v1.32.1 Remote SSH Clean PTY & Local Shell Integration Verification

    @MainActor
    func testTC_V321_RemoteSSHNeverWritesShellIntegrationScriptToPTY() async throws {
        let settings = AppSettings.shared
        let prevShell = settings.autoShellIntegrationEnabled
        defer { settings.autoShellIntegrationEnabled = prevShell }
        settings.autoShellIntegrationEnabled = true

        let session = Session(
            name: "ssh-clean-pty",
            host: "198.51.100.55",
            username: "ops",
            shellIntegrationEnabled: true
        )
        let client = NativeSSHSession(session: session, autoShellIntegration: true)
        let injectedPayloads = OSAllocatedUnfairLock<[Data]>(initialState: [])
        let reportedDirectories = OSAllocatedUnfairLock<[String]>(initialState: [])
        let probeCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        client.setDirectoryChangeHandler { dir in
            reportedDirectories.withLock { $0.append(dir) }
        }

        // 1. Even with both global & per-session shell integration enabled, post-connect only probes $HOME out-of-band
        //    and writes 0 bytes to PTY stdin / injectSink (never echoes __apex_si_loaded).
        let attempt1 = client.simulateConnectedAttemptForTesting()
        let task1 = client.schedulePostConnectShellIntegration(
            attemptId: attempt1,
            delayNanoseconds: 0,
            environmentProbe: {
                probeCalls.withLock { $0 += 1 }
                return NativeSSHSession.RemoteShellEnvironment(homeDirectory: "/home/ops", shellPath: "/bin/bash")
            },
            injectSink: { data in
                injectedPayloads.withLock { $0.append(data) }
            }
        )
        await task1.value
        XCTAssertEqual(probeCalls.withLock { $0 }, 1)
        XCTAssertEqual(reportedDirectories.withLock { $0 }, ["/home/ops"])
        XCTAssertFalse(client.didInjectShellIntegrationForAttemptForTesting)
        XCTAssertFalse(client.hasUserSentInputSinceConnectForTesting)
        XCTAssertFalse(client.hasPendingShellIntegrationTaskForTesting)
        XCTAssertEqual(
            injectedPayloads.withLock { $0.reduce(0) { $0 + $1.count } },
            0,
            "Remote SSH post-connect must write 0 bytes to PTY stdin"
        )

        // 2. Concurrent user input still triggers zero PTY script writes, while out-of-band $HOME probe remains safe.
        let attempt2 = client.simulateConnectedAttemptForTesting()
        let task2 = client.schedulePostConnectShellIntegration(
            attemptId: attempt2,
            delayNanoseconds: 50_000_000,
            environmentProbe: {
                probeCalls.withLock { $0 += 1 }
                return NativeSSHSession.RemoteShellEnvironment(homeDirectory: "/home/deploy", shellPath: "/bin/zsh")
            },
            injectSink: { data in
                injectedPayloads.withLock { $0.append(data) }
            }
        )
        try await client.sendInput(Data("ls -la\r".utf8))
        XCTAssertTrue(client.hasUserSentInputSinceConnectForTesting)
        await task2.value
        XCTAssertEqual(probeCalls.withLock { $0 }, 2)
        XCTAssertEqual(reportedDirectories.withLock { $0 }, ["/home/ops", "/home/deploy"])
        XCTAssertFalse(client.didInjectShellIntegrationForAttemptForTesting)
        XCTAssertTrue(injectedPayloads.withLock { $0.isEmpty })

        // 3. Alternate screen tracking works accurately and never causes PTY script injection.
        let attempt3 = client.simulateConnectedAttemptForTesting()
        client.recordRemotePTYOutputForTesting(Data("\u{1B}[?10".utf8))
        client.recordRemotePTYOutputForTesting(Data("49h".utf8))
        XCTAssertTrue(client.isRemoteAlternateScreenActiveForTesting)
        let task3 = client.schedulePostConnectShellIntegration(
            attemptId: attempt3,
            delayNanoseconds: 0,
            environmentProbe: {
                probeCalls.withLock { $0 += 1 }
                return NativeSSHSession.RemoteShellEnvironment(homeDirectory: "/home/ops", shellPath: "/bin/bash")
            },
            injectSink: { data in
                injectedPayloads.withLock { $0.append(data) }
            }
        )
        await task3.value
        XCTAssertFalse(client.didInjectShellIntegrationForAttemptForTesting)
        XCTAssertTrue(injectedPayloads.withLock { $0.isEmpty })
        client.recordRemotePTYOutputForTesting(Data("\u{1B}[?1049l".utf8))
        XCTAssertFalse(client.isRemoteAlternateScreenActiveForTesting)

        // 4. LocalTerminalSession silent shell integration toggle remains active and effective.
        let localClient = LocalTerminalSession(session: .local())
        XCTAssertTrue(localClient.autoShellIntegration)
        let localZshPlan = LocalTerminalSession.prepareShellIntegration(
            shellPath: "/bin/zsh",
            baseEnvironment: ["HOME": NSHomeDirectory()],
            homeDirectory: NSHomeDirectory(),
            enabled: localClient.autoShellIntegration
        )
        defer { if let dir = localZshPlan.tempDirectory { try? FileManager.default.removeItem(at: dir) } }
        XCTAssertNotNil(localZshPlan.tempDirectory)

        var localDisabledSession = Session.local()
        localDisabledSession.shellIntegrationEnabled = false
        let localDisabledClient = LocalTerminalSession(session: localDisabledSession)
        XCTAssertFalse(localDisabledClient.autoShellIntegration)
    }
}
