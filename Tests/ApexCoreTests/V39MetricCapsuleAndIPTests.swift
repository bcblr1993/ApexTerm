import XCTest
import os
@testable import ApexCore

/// Pure in-memory `UserDefaults` test double that never invokes `cfprefsd`,
/// guaranteeing zero leaked `.plist` files in `~/Library/Preferences/`.
private final class MetricCapsuleInMemoryDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Any] = [:]

    override init?(suiteName suitename: String?) {
        super.init(suiteName: nil)
    }

    convenience init() {
        self.init(suiteName: nil)!
    }

    override func object(forKey defaultName: String) -> Any? {
        lock.lock()
        defer { lock.unlock() }
        return storage[defaultName]
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        lock.lock()
        defer { lock.unlock() }
        if let value {
            storage[defaultName] = value
        } else {
            storage.removeValue(forKey: defaultName)
        }
    }

    override func set(_ value: Double, forKey defaultName: String) {
        set(NSNumber(value: value), forKey: defaultName)
    }

    override func set(_ value: Bool, forKey defaultName: String) {
        set(NSNumber(value: value), forKey: defaultName)
    }

    override func set(_ value: Int, forKey defaultName: String) {
        set(NSNumber(value: value), forKey: defaultName)
    }

    override func removeObject(forKey defaultName: String) {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: defaultName)
    }

    override func string(forKey defaultName: String) -> String? {
        object(forKey: defaultName) as? String
    }

    override func array(forKey defaultName: String) -> [Any]? {
        object(forKey: defaultName) as? [Any]
    }

    override func stringArray(forKey defaultName: String) -> [String]? {
        object(forKey: defaultName) as? [String]
    }

    override func double(forKey defaultName: String) -> Double {
        if let num = object(forKey: defaultName) as? NSNumber { return num.doubleValue }
        if let str = object(forKey: defaultName) as? String, let val = Double(str) { return val }
        return 0
    }

    override func bool(forKey defaultName: String) -> Bool {
        if let num = object(forKey: defaultName) as? NSNumber { return num.boolValue }
        return false
    }

    override func integer(forKey defaultName: String) -> Int {
        if let num = object(forKey: defaultName) as? NSNumber { return num.intValue }
        if let str = object(forKey: defaultName) as? String, let val = Int(str) { return val }
        return 0
    }
}

@MainActor
final class V39MetricCapsuleAndIPTests: XCTestCase {
    private func makeSampleSnapshot(
        cpu: Double = 6.0,
        memUsedGB: Double = 5.2,
        memTotalGB: Double = 10.0,
        diskUsedGB: Double = 35.0,
        diskTotalGB: Double = 100.0,
        rxBytesPerSec: Double = 49 * 1024,
        txBytesPerSec: Double = 52 * 1024
    ) -> ServerMetricsSnapshot {
        let gib = 1_073_741_824.0
        return ServerMetricsSnapshot(
            cpuUsagePercent: cpu,
            cpuCores: 4,
            cpuModel: "Linux Server",
            memoryTotalBytes: UInt64(memTotalGB * gib),
            memoryUsedBytes: UInt64(memUsedGB * gib),
            networkRxBytesPerSec: rxBytesPerSec,
            networkTxBytesPerSec: txBytesPerSec,
            diskTotalBytes: UInt64(diskTotalGB * gib),
            diskUsedBytes: UInt64(diskUsedGB * gib)
        )
    }

    // MARK: - 1. MetricCapsuleField Enum, Codable & Canonical Normalization

    func testMetricCapsuleFieldCasesCodableAndCanonicalNormalization() throws {
        XCTAssertEqual(MetricCapsuleField.allCases, [.cpu, .memory, .disk, .network])
        XCTAssertEqual(MetricCapsuleField.cpu.displayName, "CPU")
        XCTAssertEqual(MetricCapsuleField.memory.displayName, "内存")
        XCTAssertEqual(MetricCapsuleField.disk.displayName, "磁盘")
        XCTAssertEqual(MetricCapsuleField.network.displayName, "网络")

        for field in MetricCapsuleField.allCases {
            XCTAssertEqual(field.id, field.rawValue)
            let data = try JSONEncoder().encode(field)
            let decoded = try JSONDecoder().decode(MetricCapsuleField.self, from: data)
            XCTAssertEqual(decoded, field)
        }

        // Deduplicates and preserves canonical order [.cpu, .memory, .disk, .network]
        XCTAssertEqual(
            MetricCapsuleField.normalized([.network, .memory, .network, .cpu]),
            [.cpu, .memory, .network]
        )
        // Empty list falls back to [.cpu] so capsule is never empty
        XCTAssertEqual(MetricCapsuleField.normalized([]), [.cpu])
    }

    // MARK: - 2. AppSettings Persistence, Toggle Guard & Reset

    func testAppSettingsMetricCapsuleFieldsPersistenceToggleGuardAndReset() throws {
        let defaults = MetricCapsuleInMemoryDefaults()
        let settings = AppSettings(defaults: defaults)

        // Default is [.cpu]
        XCTAssertEqual(settings.metricCapsuleFields, [.cpu])

        // Cannot toggle off the sole active field
        settings.toggleMetricCapsuleField(.cpu)
        XCTAssertEqual(settings.metricCapsuleFields, [.cpu], "At least one metric capsule field must stay active")

        // Adding fields preserves canonical order regardless of insertion order
        settings.toggleMetricCapsuleField(.network)
        XCTAssertEqual(settings.metricCapsuleFields, [.cpu, .network])

        settings.toggleMetricCapsuleField(.memory)
        XCTAssertEqual(settings.metricCapsuleFields, [.cpu, .memory, .network])

        // Removing CPU now succeeds because other fields remain active
        settings.toggleMetricCapsuleField(.cpu)
        XCTAssertEqual(settings.metricCapsuleFields, [.memory, .network])

        // Removing memory leaves [.network], and toggling .network again is refused
        settings.toggleMetricCapsuleField(.memory)
        XCTAssertEqual(settings.metricCapsuleFields, [.network])
        settings.toggleMetricCapsuleField(.network)
        XCTAssertEqual(settings.metricCapsuleFields, [.network], "Cannot remove last remaining field")

        // Persistence round-trip across fresh AppSettings instance
        settings.setMetricCapsuleFields([.disk, .cpu, .memory, .disk])
        XCTAssertEqual(settings.metricCapsuleFields, [.cpu, .memory, .disk])
        let reloaded = AppSettings(defaults: defaults)
        XCTAssertEqual(reloaded.metricCapsuleFields, [.cpu, .memory, .disk])

        // Direct empty assignment normalizes safely to [.cpu]
        settings.metricCapsuleFields = []
        XCTAssertEqual(settings.metricCapsuleFields, [.cpu])

        // Corrupted / unknown raw values in defaults are sanitized
        defaults.set(["invalid_metric", "disk", "memory", "disk"], forKey: "settings.monitor.metricCapsuleFields")
        XCTAssertEqual(AppSettings(defaults: defaults).metricCapsuleFields, [.memory, .disk])

        defaults.set(["completely_unknown"], forKey: "settings.monitor.metricCapsuleFields")
        XCTAssertEqual(AppSettings(defaults: defaults).metricCapsuleFields, [.cpu])

        // didChangeNotification emitted when toggling or setting fields
        let notificationCount = OSAllocatedUnfairLock(initialState: 0)
        let observer = NotificationCenter.default.addObserver(
            forName: AppSettings.didChangeNotification,
            object: settings,
            queue: nil
        ) { _ in
            notificationCount.withLock { $0 += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        settings.toggleMetricCapsuleField(.memory)
        XCTAssertEqual(notificationCount.withLock { $0 }, 1)

        // resetToDefaults restores [.cpu]
        settings.setMetricCapsuleFields([.cpu, .memory, .disk, .network])
        settings.resetToDefaults()
        XCTAssertEqual(settings.metricCapsuleFields, [.cpu])
        XCTAssertEqual(AppSettings(defaults: defaults).metricCapsuleFields, [.cpu])
    }

    // MARK: - 3. MetricCapsuleDisplayFormatter Formatting & Combinations

    func testMetricCapsuleDisplayFormatterCombinationsAndNetworkUnits() {
        let snapshot = makeSampleSnapshot(
            cpu: 6.0,
            memUsedGB: 5.2,
            memTotalGB: 10.0,
            diskUsedGB: 35.0,
            diskTotalGB: 100.0,
            rxBytesPerSec: 49 * 1024,
            txBytesPerSec: 52 * 1024
        )

        XCTAssertEqual(
            MetricCapsuleDisplayFormatter.formatSummary(snapshot: snapshot, fields: [.cpu]),
            "CPU 6%"
        )
        XCTAssertEqual(
            MetricCapsuleDisplayFormatter.formatSummary(snapshot: snapshot, fields: [.memory]),
            "内存 52%"
        )
        XCTAssertEqual(
            MetricCapsuleDisplayFormatter.formatSummary(snapshot: snapshot, fields: [.disk]),
            "磁盘 35%"
        )
        XCTAssertEqual(
            MetricCapsuleDisplayFormatter.formatSummary(snapshot: snapshot, fields: [.network]),
            "↓49K/s ↑52K/s"
        )
        XCTAssertEqual(
            MetricCapsuleDisplayFormatter.formatSummary(snapshot: snapshot, fields: [.cpu, .memory]),
            "CPU 6% · 内存 52%"
        )
        XCTAssertEqual(
            MetricCapsuleDisplayFormatter.formatSummary(snapshot: snapshot, fields: [.disk, .cpu, .memory]),
            "CPU 6% · 内存 52% · 磁盘 35%"
        )
        XCTAssertEqual(
            MetricCapsuleDisplayFormatter.formatSummary(snapshot: snapshot, fields: [.network, .cpu]),
            "CPU 6% · ↓49K/s ↑52K/s"
        )
        // Empty input falls back to CPU
        XCTAssertEqual(
            MetricCapsuleDisplayFormatter.formatSummary(snapshot: snapshot, fields: []),
            "CPU 6%"
        )

        // Missing totals render "--" cleanly
        let partialSnapshot = ServerMetricsSnapshot(
            cpuUsagePercent: 12.4,
            memoryTotalBytes: 0,
            memoryUsedBytes: 0,
            diskTotalBytes: 0,
            diskUsedBytes: 0
        )
        XCTAssertEqual(
            MetricCapsuleDisplayFormatter.formatSummary(snapshot: partialSnapshot, fields: [.memory, .disk]),
            "内存 -- · 磁盘 --"
        )

        // Compact network rate units: B/s, K/s, M/s, G/s & edge cases
        XCTAssertEqual(MetricCapsuleDisplayFormatter.formatCompactNetworkRate(0), "0B/s")
        XCTAssertEqual(MetricCapsuleDisplayFormatter.formatCompactNetworkRate(-120), "0B/s")
        XCTAssertEqual(MetricCapsuleDisplayFormatter.formatCompactNetworkRate(.nan), "0B/s")
        XCTAssertEqual(MetricCapsuleDisplayFormatter.formatCompactNetworkRate(.infinity), "0B/s")
        XCTAssertEqual(MetricCapsuleDisplayFormatter.formatCompactNetworkRate(512), "512B/s")
        XCTAssertEqual(MetricCapsuleDisplayFormatter.formatCompactNetworkRate(3.4 * 1024), "3.4K/s")
        XCTAssertEqual(MetricCapsuleDisplayFormatter.formatCompactNetworkRate(49 * 1024), "49K/s")
        XCTAssertEqual(MetricCapsuleDisplayFormatter.formatCompactNetworkRate(2.5 * 1024 * 1024), "2.5M/s")
        XCTAssertEqual(MetricCapsuleDisplayFormatter.formatCompactNetworkRate(18 * 1024 * 1024), "18M/s")
        XCTAssertEqual(MetricCapsuleDisplayFormatter.formatCompactNetworkRate(1.4 * 1024 * 1024 * 1024), "1.4G/s")
    }

    // MARK: - 4. Highest Alert Severity Across Selected Fields

    func testHighestAlertSeverityRespectsOnlySelectedFields() {
        // CPU is normal (15%), Memory is warning (76%), Disk is critical (92%)
        let mixedSnapshot = makeSampleSnapshot(
            cpu: 15.0,
            memUsedGB: 7.6,
            memTotalGB: 10.0,
            diskUsedGB: 92.0,
            diskTotalGB: 100.0
        )

        // Only CPU selected -> normal (unselected critical disk does not leak)
        XCTAssertEqual(
            MetricCapsuleDisplayFormatter.highestAlertLevel(snapshot: mixedSnapshot, fields: [.cpu]),
            .normal
        )
        // CPU + Memory selected -> warning
        XCTAssertEqual(
            MetricCapsuleDisplayFormatter.highestAlertLevel(snapshot: mixedSnapshot, fields: [.cpu, .memory]),
            .warning
        )
        // CPU + Disk selected -> critical
        XCTAssertEqual(
            MetricCapsuleDisplayFormatter.highestAlertLevel(snapshot: mixedSnapshot, fields: [.cpu, .disk]),
            .critical
        )
        // Network-only -> normal
        XCTAssertEqual(
            MetricCapsuleDisplayFormatter.highestAlertLevel(snapshot: mixedSnapshot, fields: [.network]),
            .normal
        )

        // High CPU thresholds (>50 warning, >80 critical)
        let warnCPU = makeSampleSnapshot(cpu: 62.0, memUsedGB: 2.0, memTotalGB: 10.0, diskUsedGB: 20.0, diskTotalGB: 100.0)
        XCTAssertEqual(MetricCapsuleDisplayFormatter.highestAlertLevel(snapshot: warnCPU, fields: [.cpu]), .warning)

        let critCPU = makeSampleSnapshot(cpu: 88.0, memUsedGB: 2.0, memTotalGB: 10.0, diskUsedGB: 20.0, diskTotalGB: 100.0)
        XCTAssertEqual(MetricCapsuleDisplayFormatter.highestAlertLevel(snapshot: critCPU, fields: [.cpu]), .critical)

        // High Memory critical (>85)
        let critMem = makeSampleSnapshot(cpu: 10.0, memUsedGB: 9.0, memTotalGB: 10.0, diskUsedGB: 20.0, diskTotalGB: 100.0)
        XCTAssertEqual(MetricCapsuleDisplayFormatter.highestAlertLevel(snapshot: critMem, fields: [.memory]), .critical)
    }

    // MARK: - 5. Server Endpoint Formatting & Copyable Address (RFC 5737 IPs)

    func testServerEndpointDisplayAndCopyableAddress() {
        // IPv4 with default SSH port 22
        XCTAssertEqual(
            MetricCapsuleDisplayFormatter.formatEndpointDisplay(host: "198.51.100.42", port: 22),
            "198.51.100.42"
        )
        XCTAssertEqual(
            MetricCapsuleDisplayFormatter.copyableAddress(host: "198.51.100.42"),
            "198.51.100.42"
        )

        // IPv4 with custom port appends :port on display, copies clean IP
        XCTAssertEqual(
            MetricCapsuleDisplayFormatter.formatEndpointDisplay(host: "203.0.113.10", port: 2222),
            "203.0.113.10:2222"
        )
        XCTAssertEqual(
            MetricCapsuleDisplayFormatter.copyableAddress(host: " 203.0.113.10 \n"),
            "203.0.113.10"
        )

        // Hostname with whitespace
        XCTAssertEqual(
            MetricCapsuleDisplayFormatter.formatEndpointDisplay(host: "  seoul.example.net  ", port: 2200),
            "seoul.example.net:2200"
        )
        XCTAssertEqual(
            MetricCapsuleDisplayFormatter.copyableAddress(host: "  seoul.example.net  "),
            "seoul.example.net"
        )

        // IPv6 default port vs custom port (bracketed cleanly only when port != 22)
        XCTAssertEqual(
            MetricCapsuleDisplayFormatter.formatEndpointDisplay(host: "2001:db8::42", port: 22),
            "2001:db8::42"
        )
        XCTAssertEqual(
            MetricCapsuleDisplayFormatter.formatEndpointDisplay(host: "2001:db8::42", port: 2222),
            "[2001:db8::42]:2222"
        )
        XCTAssertEqual(
            MetricCapsuleDisplayFormatter.formatEndpointDisplay(host: "[2001:db8::42]", port: 2222),
            "[2001:db8::42]:2222"
        )
        XCTAssertEqual(
            MetricCapsuleDisplayFormatter.copyableAddress(host: "[2001:db8::42]"),
            "2001:db8::42"
        )

        // Invalid ports normalize to default 22 (no malformed :0 suffix)
        XCTAssertEqual(
            MetricCapsuleDisplayFormatter.formatEndpointDisplay(host: "198.51.100.42", port: 0),
            "198.51.100.42"
        )
        XCTAssertEqual(
            MetricCapsuleDisplayFormatter.formatEndpointDisplay(host: "198.51.100.42", port: 70000),
            "198.51.100.42"
        )

        // Nil or blank host returns nil
        XCTAssertNil(MetricCapsuleDisplayFormatter.formatEndpointDisplay(host: nil, port: 22))
        XCTAssertNil(MetricCapsuleDisplayFormatter.formatEndpointDisplay(host: "   \t\n ", port: 2222))
        XCTAssertNil(MetricCapsuleDisplayFormatter.copyableAddress(host: nil))
        XCTAssertNil(MetricCapsuleDisplayFormatter.copyableAddress(host: "   "))
    }
}
