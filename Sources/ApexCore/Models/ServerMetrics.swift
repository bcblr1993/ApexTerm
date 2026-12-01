import Foundation

/// Real-time server performance snapshot
public struct ServerMetricsSnapshot: Sendable, Codable, Equatable, Identifiable {
    public var id: UUID
    public var timestamp: Date
    
    // CPU
    public var cpuUsagePercent: Double // 0.0 - 100.0
    public var cpuCores: Int
    public var cpuModel: String // e.g. "Apple M1 Max", "Intel Xeon E5-2680", etc.
    
    // Memory
    public var memoryTotalBytes: UInt64
    public var memoryUsedBytes: UInt64
    public var memoryCachedBytes: UInt64
    
    public var memoryUsagePercent: Double {
        guard memoryTotalBytes > 0 else { return 0.0 }
        return Double(memoryUsedBytes) / Double(memoryTotalBytes) * 100.0
    }
    
    // Swap Memory
    public var swapTotalBytes: UInt64
    public var swapUsedBytes: UInt64
    
    public var swapUsagePercent: Double {
        guard swapTotalBytes > 0 else { return 0.0 }
        return Double(swapUsedBytes) / Double(swapTotalBytes) * 100.0
    }
    
    // Network (instantaneous rate in bytes per second)
    public var networkRxBytesPerSec: Double
    public var networkTxBytesPerSec: Double
    
    // Disk root partition & hardware attributes
    public var diskTotalBytes: UInt64
    public var diskUsedBytes: UInt64
    public var diskDevice: String // e.g. "/dev/nvme0n1p2" or "/dev/sda1"
    public var diskMountPoint: String // e.g. "/"
    public var diskType: String // e.g. "NVMe SSD", "SSD", "HDD"
    public var isSSD: Bool // true = SSD / NVMe, false = HDD
    public var disks: [DiskPartitionItem]
    
    public var diskUsagePercent: Double {
        guard diskTotalBytes > 0 else { return 0.0 }
        return Double(diskUsedBytes) / Double(diskTotalBytes) * 100.0
    }
    
    public var diskFreeBytes: UInt64 {
        diskTotalBytes > diskUsedBytes ? (diskTotalBytes - diskUsedBytes) : 0
    }
    
    public var diskBadgeText: String {
        if diskType.contains("NVMe") {
            return "NVMe 固态"
        } else if isSSD {
            return "SSD 固态"
        } else {
            return "HDD 机械"
        }
    }
    
    // Load average (1m, 5m, 15m)
    public var loadAvg1m: Double
    public var loadAvg5m: Double
    public var loadAvg15m: Double
    
    // Uptime
    public var uptimeSeconds: UInt64
    
    // Top resource consuming processes
    public var topProcesses: [ProcessMetricItem]

    // Optional static hardware metadata & extended IO / GPU telemetry (v1.32.0, backward-compatible)
    public var osName: String?
    public var architecture: String?
    public var diskIO: DiskIOMetric?
    public var gpus: [GPUMetricItem]?
    
    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        cpuUsagePercent: Double = 0.0,
        cpuCores: Int = 1,
        cpuModel: String = "",
        memoryTotalBytes: UInt64 = 0,
        memoryUsedBytes: UInt64 = 0,
        memoryCachedBytes: UInt64 = 0,
        swapTotalBytes: UInt64 = 0,
        swapUsedBytes: UInt64 = 0,
        networkRxBytesPerSec: Double = 0.0,
        networkTxBytesPerSec: Double = 0.0,
        diskTotalBytes: UInt64 = 0,
        diskUsedBytes: UInt64 = 0,
        diskDevice: String = "",
        diskMountPoint: String = "/",
        diskType: String = "SSD",
        isSSD: Bool = true,
        disks: [DiskPartitionItem] = [],
        loadAvg1m: Double = 0.0,
        loadAvg5m: Double = 0.0,
        loadAvg15m: Double = 0.0,
        uptimeSeconds: UInt64 = 0,
        topProcesses: [ProcessMetricItem] = [],
        osName: String? = nil,
        architecture: String? = nil,
        diskIO: DiskIOMetric? = nil,
        gpus: [GPUMetricItem]? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.cpuUsagePercent = cpuUsagePercent
        self.cpuCores = cpuCores
        self.cpuModel = cpuModel
        self.memoryTotalBytes = memoryTotalBytes
        self.memoryUsedBytes = memoryUsedBytes
        self.memoryCachedBytes = memoryCachedBytes
        self.swapTotalBytes = swapTotalBytes
        self.swapUsedBytes = swapUsedBytes
        self.networkRxBytesPerSec = networkRxBytesPerSec
        self.networkTxBytesPerSec = networkTxBytesPerSec
        self.diskTotalBytes = diskTotalBytes
        self.diskUsedBytes = diskUsedBytes
        self.diskDevice = diskDevice
        self.diskMountPoint = diskMountPoint
        self.diskType = diskType
        self.isSSD = isSSD
        self.disks = disks
        self.loadAvg1m = loadAvg1m
        self.loadAvg5m = loadAvg5m
        self.loadAvg15m = loadAvg15m
        self.uptimeSeconds = uptimeSeconds
        self.topProcesses = topProcesses
        self.osName = osName
        self.architecture = architecture
        self.diskIO = diskIO
        self.gpus = gpus
    }
}

/// Real-time aggregate block-device I/O throughput parsed from `/proc/diskstats`.
public struct DiskIOMetric: Sendable, Codable, Equatable {
    public let readBytesPerSec: Double
    public let writeBytesPerSec: Double
    public let readIOPS: Double
    public let writeIOPS: Double
    public let deviceCount: Int

    public init(
        readBytesPerSec: Double,
        writeBytesPerSec: Double,
        readIOPS: Double = 0.0,
        writeIOPS: Double = 0.0,
        deviceCount: Int = 1
    ) {
        self.readBytesPerSec = readBytesPerSec
        self.writeBytesPerSec = writeBytesPerSec
        self.readIOPS = readIOPS
        self.writeIOPS = writeIOPS
        self.deviceCount = deviceCount
    }
}

/// Optional NVIDIA GPU telemetry parsed from `nvidia-smi`.
public struct GPUMetricItem: Sendable, Codable, Equatable, Identifiable {
    public var id: Int { index }
    public let index: Int
    public let name: String
    public let utilizationPercent: Double
    public let memoryUsedMB: Double
    public let memoryTotalMB: Double
    public let temperatureCelsius: Double?
    public let powerDrawWatts: Double?

    public var memoryUsagePercent: Double {
        guard memoryTotalMB > 0 else { return 0.0 }
        return min(max(memoryUsedMB / memoryTotalMB * 100.0, 0.0), 100.0)
    }

    public init(
        index: Int,
        name: String,
        utilizationPercent: Double,
        memoryUsedMB: Double,
        memoryTotalMB: Double,
        temperatureCelsius: Double? = nil,
        powerDrawWatts: Double? = nil
    ) {
        self.index = index
        self.name = name
        self.utilizationPercent = utilizationPercent
        self.memoryUsedMB = memoryUsedMB
        self.memoryTotalMB = memoryTotalMB
        self.temperatureCelsius = temperatureCelsius
        self.powerDrawWatts = powerDrawWatts
    }
}

/// One-time static hardware metadata probed once upon session establishment.
public struct StaticHostInfo: Sendable, Codable, Equatable {
    public var osName: String
    public var architecture: String
    public var cpuCores: Int
    public var cpuModel: String
    public var diskType: String
    public var isSSD: Bool
    public var gpuModel: String?

    public init(
        osName: String = "",
        architecture: String = "",
        cpuCores: Int = 0,
        cpuModel: String = "",
        diskType: String = "",
        isSSD: Bool = true,
        gpuModel: String? = nil
    ) {
        self.osName = osName
        self.architecture = architecture
        self.cpuCores = cpuCores
        self.cpuModel = cpuModel
        self.diskType = diskType
        self.isSSD = isSSD
        self.gpuModel = gpuModel
    }
}

/// Partition-level disk metric item
public struct DiskPartitionItem: Sendable, Codable, Equatable, Identifiable {
    public var id: String { mountPoint }
    public let filesystem: String
    public let mountPoint: String
    public let totalBytes: UInt64
    public let usedBytes: UInt64
    public let isSSD: Bool
    public let diskType: String // e.g. "NVMe SSD", "SSD", "HDD"
    
    public var usagePercent: Double {
        guard totalBytes > 0 else { return 0.0 }
        return Double(usedBytes) / Double(totalBytes) * 100.0
    }
    
    public var freeBytes: UInt64 {
        totalBytes > usedBytes ? (totalBytes - usedBytes) : 0
    }
    
    public var badgeText: String {
        if diskType.contains("NVMe") {
            return "NVMe 固态"
        } else if isSSD {
            return "SSD 固态"
        } else {
            return "HDD 机械"
        }
    }
    
    public init(filesystem: String, mountPoint: String, totalBytes: UInt64, usedBytes: UInt64, isSSD: Bool, diskType: String) {
        self.filesystem = filesystem
        self.mountPoint = mountPoint
        self.totalBytes = totalBytes
        self.usedBytes = usedBytes
        self.isSSD = isSSD
        self.diskType = diskType
    }
}

/// Process-level resource metric item
public struct ProcessMetricItem: Sendable, Codable, Equatable, Identifiable {
    public var id: Int { pid }
    public let pid: Int
    public let user: String
    public let cpuPercent: Double
    public let memPercent: Double
    public let command: String
    
    public init(pid: Int, user: String, cpuPercent: Double, memPercent: Double, command: String) {
        self.pid = pid
        self.user = user
        self.cpuPercent = cpuPercent
        self.memPercent = memPercent
        self.command = command
    }
}

/// Historical timeseries ring buffer for dynamic Swift Charts rendering
public final class MetricsHistoryStore: @unchecked Sendable {
    private let maxEntries: Int
    private var snapshots: [ServerMetricsSnapshot] = []
    private let lock = NSLock()
    
    public init(maxEntries: Int = 60) {
        self.maxEntries = maxEntries
    }
    
    public func append(_ snapshot: ServerMetricsSnapshot) {
        lock.lock()
        defer { lock.unlock() }
        snapshots.append(snapshot)
        if snapshots.count > maxEntries {
            snapshots.removeFirst(snapshots.count - maxEntries)
        }
    }
    
    public var allSnapshots: [ServerMetricsSnapshot] {
        lock.lock()
        defer { lock.unlock() }
        return snapshots
    }
    
    public var latest: ServerMetricsSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        return snapshots.last
    }
    
    public func clear() {
        lock.lock()
        defer { lock.unlock() }
        snapshots.removeAll()
    }
}
