import XCTest
import SwiftUI
import AppKit
@testable import ApexSSH
@testable import ApexCore
@testable import ApexUI

@MainActor
final class WorkspaceResizeRegressionTests: XCTestCase {
    func testWorkspaceMouseDragsCommitAtPointer() throws {
        let suite = "Resize.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(InMemoryTestUserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomainAndPlist(forName: suite) }
        let presentation = MetricsDetailPresentation(defaults: defaults)
        presentation.isPinned = true
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let session = Session(name: "Demo", host: "example.invalid", username: "demo")
        let tab = TerminalTabItem(session: session, sshClient: MockSSHSession(session: session))
        var widths: [CGFloat] = [372]
        var ratios: [CGFloat] = [0.6]
        let view = WorkspaceMainAreaWithMetricsDock(
            store: SessionStore(baseDirectory: temp), tab: tab, activeTabs: [tab], isBroadcastActive: false,
            isSFTPVisible: .constant(true), splitRatio: Binding(get: { ratios.last! }, set: { ratios.append($0) }),
            metricsPresentation: presentation,
            metricsDockWidth: Binding(get: { widths.last! }, set: { widths.append($0) }),
            transferPresentation: TransferDrawerPresentation()
        )
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 600),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: view.apexTheme())
        window.contentView = host
        window.alphaValue = 0
        window.orderFront(nil)
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        func terminalFrame(_ view: NSView) -> CGRect? {
            let rect = host.convert(view.bounds, from: view)
            if view is NSScrollView && rect.origin == .zero { return rect }
            for child in view.subviews {
                if let frame = terminalFrame(child) { return frame }
            }
            return nil
        }
        func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: 600 - y),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
            window.sendEvent(event)
            RunLoop.main.run(until: Date().addingTimeInterval(0.015))
            host.layoutSubtreeIfNeeded()
        }
        try mouse(.leftMouseDown, 624, 300)
        for x: CGFloat in [623, 620, 610, 590, 590, 607] {
            try mouse(.leftMouseDragged, x, 300)
            XCTAssertEqual(try XCTUnwrap(terminalFrame(host)).width, x - 4, accuracy: 0.5)
        }
        XCTAssertEqual(widths, [372])
        try mouse(.leftMouseUp, 607, 300)
        XCTAssertEqual(widths, [372, 389])
        XCTAssertEqual(try XCTUnwrap(terminalFrame(host)).width, 603, accuracy: 0.5)
        try mouse(.leftMouseDown, 300, 364)
        for y: CGFloat in [365, 369, 400, 400, 380] {
            try mouse(.leftMouseDragged, 300, y)
            XCTAssertEqual(try XCTUnwrap(terminalFrame(host)).height, y - 4, accuracy: 0.5)
        }
        XCTAssertEqual(ratios, [0.6])
        try mouse(.leftMouseUp, 300, 380)
        XCTAssertEqual(ratios.count, 2)
        XCTAssertEqual(try XCTUnwrap(terminalFrame(host)).height, 376, accuracy: 0.5)
        XCTAssertEqual((ratios.last ?? 0) * 600, 376, accuracy: 0.01)
    }

    func testFileDividerCannotSnapOnCommit() {
        for height: CGFloat in [0, 8, 150, 400, 600, 900, 1440, 2160] {
            for desired: CGFloat in [-1, 0.18, 0.5, 0.9, 2] {
                let shown = WorkspaceActiveTabSplitView.clampedSplitRatio(desired, availableHeight: height)
                let stored = min(max(shown, 0.2), 0.85)
                XCTAssertEqual(WorkspaceActiveTabSplitView.clampedSplitRatio(stored, availableHeight: height),
                               shown, accuracy: 0.00001, "height \(height)")
            }
        }
    }

    func testHistoryTicksFitActualPlotWidth() {
        let points = (0...10).map { ServerMetricsSnapshot(timestamp: Date(timeIntervalSince1970: Double($0))) }
        let first = points[0].timestamp
        let last = points[10].timestamp
        XCTAssertEqual(MetricDetailView.chartXAxisTimestamps(for: points, chartWidth: 120), [last])
        XCTAssertEqual(MetricDetailView.chartXAxisTimestamps(for: points, chartWidth: 200), [first, last])
        XCTAssertEqual(MetricDetailView.chartXAxisTimestamps(for: points, chartWidth: 332), [first, points[5].timestamp, last])
        XCTAssertTrue(MetricDetailView.chartXAxisTimestamps(for: [], chartWidth: 0).isEmpty)
    }

    func testMonitorHandleSurvivesOvershootAndCompactBoundary() {
        let clamp = WorkspaceMainAreaWithMetricsDock.clampedDockedWidth
        XCTAssertGreaterThanOrEqual(clamp(-100, 400), 160)
        for preference: CGFloat in [-20, 180, 372, 720] {
            let compact = clamp(preference, 487)
            let wider = clamp(preference, 488)
            XCTAssertLessThanOrEqual(abs(wider - compact), 1)
        }
    }

    func testNoLayoutFeedbackFromToolbarOrHover() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/ApexUI")
        let files = try String(contentsOf: root.appendingPathComponent("SFTP/SFTPView.swift"), encoding: .utf8)
        XCTAssertFalse(files.contains("@State var toolbarWidth"), "Measure the parent proposal independently of toolbar contents")
        XCTAssertTrue(files.contains("SFTPDualPaneLayout("))
        let pills = try String(contentsOf: root.appendingPathComponent("Workspace/QuickCommandBarView.swift"), encoding: .utf8)
        XCTAssertFalse(pills.contains(".scaleEffect(isHovered"))
        let handle = try String(contentsOf: root.appendingPathComponent("ApexStyle.swift"), encoding: .utf8)
        XCTAssertFalse(handle.contains(".frame(width: isHovered"))
    }

    func testConstrainedPaneMovesFromVisibleEdge() {
        for (length, minimum): (CGFloat, CGFloat) in [(240, 80), (160, 60)] {
            for delta: CGFloat in [1, 2, 5, 10, 20] {
                let value = WorkspaceActiveTabSplitView.paneRatio(0.15, translation: delta, length: length, minimum: minimum)
                XCTAssertEqual(value * length, minimum + delta, accuracy: 0.001)
            }
        }
        XCTAssertEqual(WorkspaceActiveTabSplitView.paneRatio(0.4, translation: 100, length: 0, minimum: 60), 0.5)
    }

    func testResizeKeepsCurrentDirectoryVisible() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ApexUI/SFTP/LocalDualPaneView.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(source.contains(".defaultScrollAnchor(.trailing)"))
        XCTAssertTrue(source.contains(".frame(minWidth: viewport.size.width, alignment: .leading)"))
    }

    func testDualPaneScrollsOnlyBelowCombinedMinimum() throws {
        func findScroll(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            for child in view.subviews {
                if let scroll = findScroll(child) { return scroll }
            }
            return nil
        }
        let host = NSHostingView(rootView: SFTPDualPaneLayout(local: Color.blue, remote: Color.green))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        for width: CGFloat in [320, 800, 240] {
            window.setContentSize(NSSize(width: width, height: 200))
            window.layoutIfNeeded()
            host.layoutSubtreeIfNeeded()
            let scroll = try XCTUnwrap(findScroll(host))
            let content = try XCTUnwrap(scroll.documentView)
            XCTAssertEqual(scroll.contentSize.width, width, accuracy: 1)
            XCTAssertEqual(content.frame.width, max(550, width), accuracy: 1)
            XCTAssertGreaterThan(content.frame.height, 150)
        }
    }

    func testRecheckPreservesStagedUpdate() async {
        let manager = UpdateManager(distributionChannel: .direct) { _ in
            XCTFail("Should present the staged release")
            throw URLError(.cancelled)
        }
        let ready = UpdateCheckStatus.readyToRestart(version: "2.1.0", stagingAppURL: FileManager.default.temporaryDirectory)
        manager.status = ready
        await manager.checkForUpdates(manual: true)
        XCTAssertEqual(manager.status, ready)
        XCTAssertTrue(manager.isUpdateSheetPresented)
    }

    func testFailedRecheckDoesNotOfferCachedDownload() async {
        let manager = UpdateManager(distributionChannel: .direct) { request in
            (Data(), HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!)
        }
        manager.latestRelease = ReleaseInfo(version: manager.currentVersion, releaseDate: "", title: "", notes: "",
                                            downloadUrl: "https://example.invalid")
        await manager.checkForUpdates(manual: false, promptSheet: false)
        guard case .failed = manager.status else { return XCTFail("Expected failed check") }
        XCTAssertNil(manager.latestRelease)
    }
}
