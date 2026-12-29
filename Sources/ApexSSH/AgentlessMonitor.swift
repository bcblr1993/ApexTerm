import Foundation
import ApexCore

/// Zero-agent remote metrics parser for Linux and macOS
public final class AgentlessMonitor: Sendable {
    public init() {}
    
    /// Script payload sent to remote Linux host over lightweight SSH channel
    public static let linuxProbeCommand = """
    LC_ALL=C; export LC_ALL; cat /proc/stat /proc/meminfo /proc/net/dev 2>/dev/null; echo "---DISKSTATS---"; cat /proc/diskstats 2>/dev/null; echo "---DF---"; df -kPT 2>/dev/null || df -kP 2>/dev/null; echo "---UPTIME---"; cat /proc/uptime 2>/dev/null; echo "---LOAD---"; cat /proc/loadavg 2>/dev/null; echo "---TOP---"; (ps -eo pid,user,%cpu,%mem,comm --sort=-%cpu 2>/dev/null || ps -eo pid,user,%cpu,%mem,comm 2>/dev/null || ps -o pid,user,rss,comm 2>/dev/null) | head -6; echo "---CPUMODEL---"; (grep -m1 "model name" /proc/cpuinfo 2>/dev/null || grep -m1 "Hardware" /proc/cpuinfo 2>/dev/null || uname -m) | cut -d: -f2 | sed 's/^[ \t]*//'; echo "---DISKTYPE---"; ROOT_DEV=$(df -P / 2>/dev/null | tail -1 | awk '{print $1}' | sed 's|/dev/||'); PARENT_DEV=$(echo "$ROOT_DEV" | sed -E 's/p?[0-9]+$//'); if [ -f "/sys/block/$PARENT_DEV/queue/rotational" ]; then if [ "$(cat /sys/block/$PARENT_DEV/queue/rotational 2>/dev/null)" = "0" ]; then if echo "$ROOT_DEV" | grep -q "nvme"; then echo "NVMe SSD"; else echo "SSD"; fi; else echo "HDD"; fi; elif echo "$ROOT_DEV" | grep -q "nvme"; then echo "NVMe SSD"; elif lsblk -d -n -o rota "/dev/$PARENT_DEV" 2>/dev/null | grep -q "0"; then echo "SSD"; elif lsblk -d -n -o rota "/dev/$PARENT_DEV" 2>/dev/null | grep -q "1"; then echo "HDD"; else echo "SSD"; fi; if command -v nvidia-smi >/dev/null 2>&1; then echo "---GPU---"; nvidia-smi --query-gpu=index,name,utilization.gpu,memory.used,memory.total,temperature.gpu,power.draw --format=csv,noheader,nounits 2>/dev/null; fi
    """
    
    /// Script payload sent to remote macOS host
    public static let macosProbeCommand = """
    LC_ALL=C; export LC_ALL; top -l 1 -n 0 -s 0 | grep -E "CPU usage|PhysMem"; echo "---SWAP---"; sysctl -n vm.swapusage 2>/dev/null; echo "---CORES---"; sysctl -n hw.ncpu 2>/dev/null || echo "8"; echo "---DF---"; df -kP 2>/dev/null; echo "---UPTIME---"; uptime; echo "---NET---"; netstat -ib -n 2>/dev/null | awk '$1 ~ /^en[0-9]+$/ && $3 ~ /^<Link#/ { rx += $(NF-4); tx += $(NF-1) } END { printf "en0 1500 <Link#1> 00:00:00:00:00:00 0 0 %.0f 0 0 %.0f 0\\n", rx, tx }'; echo "---TOP---"; ps -eo pid,user,%cpu,%mem,comm -r 2>/dev/null | head -6; echo "---CPUMODEL---"; sysctl -n machdep.cpu.brand_string 2>/dev/null || sysctl -n hw.model; echo "---DISKTYPE---"; if diskutil info / 2>/dev/null | grep -q "Solid State: *Yes"; then if diskutil info / 2>/dev/null | grep -E -q "Apple Fabric|PCI-Express|NVMe"; then echo "NVMe SSD"; else echo "SSD"; fi; else echo "HDD"; fi
    """
    
    /// Auto-detecting multi-OS probe command
    public static let autoProbeCommand = """
    LC_ALL=C; export LC_ALL
    if [ "$(uname)" = "Darwin" ]; then
        \(macosProbeCommand)
    else
        \(linuxProbeCommand)
    fi
    """

    // MARK: - Static/Dynamic Separation & Persistent Single-Stream Probe (v1.32.0)

    public static let frameStartMarker = "===AETHER_FRAME_START==="
    public static let frameEndMarker = "===AETHER_FRAME_END==="

    /// One-time static hardware/OS probe executed once after connection establishment.
    public static let staticProbeCommand = """
    LC_ALL=C; export LC_ALL
    echo "---OS---"
    uname -s 2>/dev/null
    uname -m 2>/dev/null
    if [ "$(uname)" = "Darwin" ]; then
        sw_vers -productName 2>/dev/null; sw_vers -productVersion 2>/dev/null
        echo "---CORES---"
        sysctl -n hw.ncpu 2>/dev/null || echo "8"
        echo "---CPUMODEL---"
        sysctl -n machdep.cpu.brand_string 2>/dev/null || sysctl -n hw.model 2>/dev/null
        echo "---DISKTYPE---"
        if diskutil info / 2>/dev/null | grep -q "Solid State: *Yes"; then
            if diskutil info / 2>/dev/null | grep -E -q "Apple Fabric|PCI-Express|NVMe"; then echo "NVMe SSD"; else echo "SSD"; fi
        else
            echo "HDD"
        fi
    else
        (grep -m1 '^PRETTY_NAME=' /etc/os-release 2>/dev/null | cut -d= -f2- | tr -d '"') || uname -rs 2>/dev/null
        echo "---CORES---"
        nproc 2>/dev/null || grep -c '^processor' /proc/cpuinfo 2>/dev/null || echo "1"
        echo "---CPUMODEL---"
        (grep -m1 "model name" /proc/cpuinfo 2>/dev/null || grep -m1 "Hardware" /proc/cpuinfo 2>/dev/null || uname -m) | cut -d: -f2 | sed 's/^[ \t]*//'
        echo "---DISKTYPE---"
        ROOT_DEV=$(df -P / 2>/dev/null | tail -1 | awk '{print $1}' | sed 's|/dev/||')
        PARENT_DEV=$(echo "$ROOT_DEV" | sed -E 's/p?[0-9]+$//')
        if [ -f "/sys/block/$PARENT_DEV/queue/rotational" ]; then
            if [ "$(cat /sys/block/$PARENT_DEV/queue/rotational 2>/dev/null)" = "0" ]; then
                if echo "$ROOT_DEV" | grep -q "nvme"; then echo "NVMe SSD"; else echo "SSD"; fi
            else
                echo "HDD"
            fi
        elif echo "$ROOT_DEV" | grep -q "nvme"; then
            echo "NVMe SSD"
        elif lsblk -d -n -o rota "/dev/$PARENT_DEV" 2>/dev/null | grep -q "0"; then
            echo "SSD"
        elif lsblk -d -n -o rota "/dev/$PARENT_DEV" 2>/dev/null | grep -q "1"; then
            echo "HDD"
        else
            echo "SSD"
        fi
        if command -v nvidia-smi >/dev/null 2>&1; then
            echo "---GPUMODEL---"
            nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | head -1
        fi
    fi
    """

    /// Dynamic-only Linux metrics snippet (excludes static cpuinfo/lsblk queries).
    public static let dynamicLinuxProbeSnippet = """
    cat /proc/stat /proc/meminfo /proc/net/dev 2>/dev/null; echo "---DISKSTATS---"; cat /proc/diskstats 2>/dev/null; echo "---DF---"; df -kPT 2>/dev/null || df -kP 2>/dev/null; echo "---UPTIME---"; cat /proc/uptime 2>/dev/null; echo "---LOAD---"; cat /proc/loadavg 2>/dev/null; echo "---TOP---"; (ps -eo pid,user,%cpu,%mem,comm --sort=-%cpu 2>/dev/null || ps -eo pid,user,%cpu,%mem,comm 2>/dev/null || ps -o pid,user,rss,comm 2>/dev/null) | head -6; if command -v nvidia-smi >/dev/null 2>&1; then echo "---GPU---"; nvidia-smi --query-gpu=index,name,utilization.gpu,memory.used,memory.total,temperature.gpu,power.draw --format=csv,noheader,nounits 2>/dev/null; fi
    """

    /// Dynamic-only macOS metrics snippet (excludes static brand_string/diskutil queries).
    public static let dynamicMacOSProbeSnippet = """
    top -l 1 -n 0 -s 0 | grep -E "CPU usage|PhysMem"; echo "---SWAP---"; sysctl -n vm.swapusage 2>/dev/null; echo "---CORES---"; sysctl -n hw.ncpu 2>/dev/null || echo "8"; echo "---DF---"; df -kP 2>/dev/null; echo "---UPTIME---"; uptime; echo "---NET---"; netstat -ib -n 2>/dev/null | awk '$1 ~ /^en[0-9]+$/ && $3 ~ /^<Link#/ { rx += $(NF-4); tx += $(NF-1) } END { printf "en0 1500 <Link#1> 00:00:00:00:00:00 0 0 %.0f 0 0 %.0f 0\\n", rx, tx }'; echo "---TOP---"; ps -eo pid,user,%cpu,%mem,comm -r 2>/dev/null | head -6
    """

    /// One-shot dynamic probe used as fallback when persistent streaming is unavailable.
    public static let dynamicAutoProbeCommand = """
    LC_ALL=C; export LC_ALL
    if [ "$(uname)" = "Darwin" ]; then
        \(dynamicMacOSProbeSnippet)
    else
        \(dynamicLinuxProbeSnippet)
    fi
    """

    /// Generates a persistent framed single-stream probe command (`===AETHER_FRAME_START===` / `===AETHER_FRAME_END===`)
    /// with POSIX `trap` + broken-pipe `exit 0` guards so disconnecting the SSH pipe never leaves remote orphan loops.
    public static func persistentStreamProbeCommand(intervalSeconds: Int = 2) -> String {
        let interval = min(max(intervalSeconds, 1), 60)
        return """
        LC_ALL=C; export LC_ALL
        trap 'exit 0' PIPE INT TERM HUP
        OS_NAME=$(uname -s 2>/dev/null || echo Linux)
        while :; do
            printf '%s\\n' '\(frameStartMarker)' || exit 0
            if [ "$OS_NAME" = "Darwin" ]; then
                \(dynamicMacOSProbeSnippet)
            else
                \(dynamicLinuxProbeSnippet)
            fi
            printf '%s\\n' '\(frameEndMarker)' || exit 0
            sleep \(interval) || exit 0
        done
        """
    }

    /// Parses output from `staticProbeCommand` into cached `StaticHostInfo`.
    public static func parseStaticHostInfo(_ raw: String) -> StaticHostInfo {
        var info = StaticHostInfo()
        var currentSection = ""
        var osLines: [String] = []
        for rawLine in raw.split(separator: "\n", omittingEmptySubsequences: true) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if trimmed.hasPrefix("---") && trimmed.hasSuffix("---") {
                currentSection = trimmed
                continue
            }
            switch currentSection {
            case "---OS---":
                osLines.append(trimmed)
            case "---CORES---":
                if let c = Int(trimmed), c > 0 { info.cpuCores = c }
            case "---CPUMODEL---":
                if info.cpuModel.isEmpty { info.cpuModel = trimmed }
            case "---DISKTYPE---":
                if info.diskType.isEmpty {
                    info.diskType = trimmed
                    info.isSSD = !trimmed.contains("HDD")
                }
            case "---GPUMODEL---":
                if info.gpuModel == nil { info.gpuModel = trimmed }
            default:
                break
            }
        }
        if let firstOS = osLines.first {
            if osLines.count >= 3 && firstOS == "Darwin" {
                info.architecture = osLines[1]
                info.osName = osLines.dropFirst(2).joined(separator: " ")
            } else if osLines.count >= 2 {
                info.architecture = osLines[1]
                info.osName = osLines.count >= 3 ? osLines[2] : firstOS
            } else {
                info.osName = firstOS
            }
        }
        return info
    }

    /// Incremental UTF-8 frame extractor for `persistentStreamProbeCommand` output.
    public struct AgentlessFrameDecoder: Sendable {
        private var buffer = ""
        private static let maxBufferChars = 512 * 1024

        public init() {}

        public mutating func append(_ chunk: String) -> [String] {
            guard !chunk.isEmpty else { return [] }
            let normalized = chunk.contains("\r") ? chunk.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n") : chunk
            buffer.append(normalized)
            if buffer.count > Self.maxBufferChars {
                buffer = String(buffer.suffix(Self.maxBufferChars / 2))
            }

            var frames: [String] = []
            while let startRange = buffer.range(of: AgentlessMonitor.frameStartMarker) {
                let payloadStart = startRange.upperBound
                guard let endRange = buffer.range(of: AgentlessMonitor.frameEndMarker, range: payloadStart..<buffer.endIndex) else {
                    // Discard any partial noise before the active frame start marker.
                    if startRange.lowerBound > buffer.startIndex {
                        buffer.removeSubrange(buffer.startIndex..<startRange.lowerBound)
                    }
                    break
                }
                let frameBody = String(buffer[payloadStart..<endRange.lowerBound])
                    .trimmingCharacters(in: .newlines)
                if !frameBody.isEmpty {
                    frames.append(frameBody)
                }
                buffer.removeSubrange(buffer.startIndex..<endRange.upperBound)
            }
            return frames
        }
    }
    
    /// Full process inspection command returning Top 45 processes with complete attributes (including BusyBox/POSIX fallbacks)
    public static let processInspectorProbeCommand = """
    LC_ALL=C; export LC_ALL
    if [ "$(uname)" = "Darwin" ]; then
        ps -eo pid,user,%cpu,%mem,rss,vsz,stat,comm,command -r 2>/dev/null | head -46
    else
        (ps -eo pid,user,%cpu,%mem,rss,vsz,stat,comm,args --sort=-%cpu 2>/dev/null || ps -eo pid,user,%cpu,%mem,rss,vsz,stat,comm,args 2>/dev/null || ps -o pid,user,rss,vsz,stat,comm,args 2>/dev/null || ps -o pid,user,vsz,stat,comm,args 2>/dev/null) | head -46
    fi
    """

    /// Listening TCP/UDP sockets probe command with automatic multi-OS fallback (`lsof` on Darwin, `ss` or `netstat` on Linux).
    /// Prioritizes TCP listening sockets ahead of UDP so hosts with many ephemeral UDP sockets never truncate TCP ports (e.g. SSH :22).
    public static let listeningPortsProbeCommand = """
    LC_ALL=C; export LC_ALL
    if [ "$(uname)" = "Darwin" ]; then
        lsof -iTCP -sTCP:LISTEN -P -n 2>/dev/null | head -120
    elif command -v ss >/dev/null 2>&1; then
        ss -tulpnH 2>/dev/null | awk '/^tcp/ { if (++t <= 120) print; next } { if (++u <= 80) udp[u] = $0 } END { for (i = 1; i <= u; i++) print udp[i] }'
    else
        netstat -tulpn 2>/dev/null | awk '/^tcp/ { if (++t <= 120) print; next } { if (++u <= 80) udp[u] = $0 } END { for (i = 1; i <= u; i++) print udp[i] }'
    fi
    """
    
    /// Systemd service states query command (returns empty output on macOS/Alpine/BSD hosts without systemctl)
    public static func systemdServicesProbeCommand(services: [String] = ["nginx", "docker", "redis", "mysql", "sshd", "postgresql", "caddy"]) -> String {
        let safeServices = services
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { isValidSystemdUnitName($0) }
            .map { posixSingleQuoted($0) }
        guard !safeServices.isEmpty else { return "" }
        let joined = safeServices.joined(separator: " ")
        return """
        LC_ALL=C; export LC_ALL
        if command -v systemctl >/dev/null 2>&1; then
            for s in \(joined); do
                systemctl is-active "$s" 2>/dev/null || echo "inactive"
            done
        fi
        """
    }

    // MARK: - Container & Dynamic Systemd Agentless Commands (v1.24.0)

    public struct ContainerProbeResult: Sendable, Equatable {
        public let runtime: ContainerRuntime?
        public let items: [ContainerItem]
        public let errorMessage: String?

        public init(runtime: ContainerRuntime?, items: [ContainerItem], errorMessage: String? = nil) {
            self.runtime = runtime
            self.items = items
            self.errorMessage = errorMessage
        }
    }

    public static func posixSingleQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Strict whitelist for container IDs or names (`[A-Za-z0-9_.-]`, non-empty, never flag-prefixed).
    public static func isValidContainerID(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 128, !id.hasPrefix("-"), !id.hasPrefix(".") else { return false }
        return id.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57) // 0-9
                || (scalar.value >= 65 && scalar.value <= 90) // A-Z
                || (scalar.value >= 97 && scalar.value <= 122) // a-z
                || scalar == "_" || scalar == "." || scalar == "-"
        }
    }

    /// Strict whitelist for systemd unit names (`[A-Za-z0-9@_.:-]`, non-empty, never flag-prefixed).
    public static func isValidSystemdUnitName(_ unit: String) -> Bool {
        guard !unit.isEmpty, unit.count <= 128, !unit.hasPrefix("-"), !unit.hasPrefix(".") else { return false }
        return unit.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57)
                || (scalar.value >= 65 && scalar.value <= 90)
                || (scalar.value >= 97 && scalar.value <= 122)
                || scalar == "@" || scalar == "_" || scalar == "." || scalar == ":" || scalar == "-"
        }
    }

    public static let noContainerRuntimeSentinel = "---NO-CONTAINER-RUNTIME---"

    /// Auto-detects Docker or Podman on remote hosts (falling back to Podman if Docker fails) and outputs tab-separated container rows.
    public static let containerListProbeCommand = """
    LC_ALL=C; export LC_ALL
    if command -v docker >/dev/null 2>&1; then
        DOCKER_OUT=$(docker ps -a --format '{{.ID}}\t{{.Names}}\t{{.Image}}\t{{.State}}\t{{.Status}}\t{{.Ports}}' 2>&1)
        DOCKER_RC=$?
        if [ $DOCKER_RC -eq 0 ]; then
            echo "---RUNTIME:docker---"
            printf '%s\\n' "$DOCKER_OUT"
        elif command -v podman >/dev/null 2>&1; then
            PODMAN_OUT=$(podman ps -a --format '{{.ID}}\t{{.Names}}\t{{.Image}}\t{{.State}}\t{{.Status}}\t{{.Ports}}' 2>&1)
            PODMAN_RC=$?
            if [ $PODMAN_RC -eq 0 ]; then
                echo "---RUNTIME:podman---"
                printf '%s\\n' "$PODMAN_OUT"
            else
                echo "---RUNTIME:docker---"
                printf '%s\\n' "$DOCKER_OUT"
            fi
        else
            echo "---RUNTIME:docker---"
            printf '%s\\n' "$DOCKER_OUT"
        fi
    elif command -v podman >/dev/null 2>&1; then
        echo "---RUNTIME:podman---"
        podman ps -a --format '{{.ID}}\t{{.Names}}\t{{.Image}}\t{{.State}}\t{{.Status}}\t{{.Ports}}' 2>&1
    else
        echo "---NO-CONTAINER-RUNTIME---"
    fi
    """

    public static func parseContainerProbeResult(_ raw: String) -> ContainerProbeResult {
        var runtime: ContainerRuntime? = nil
        var items: [ContainerItem] = []
        var diagnosticLines: [String] = []

        for rawLine in raw.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if trimmed == noContainerRuntimeSentinel {
                return ContainerProbeResult(runtime: nil, items: [], errorMessage: nil)
            }
            if trimmed == "---RUNTIME:docker---" {
                runtime = .docker
                continue
            }
            if trimmed == "---RUNTIME:podman---" {
                runtime = .podman
                continue
            }
            if rawLine.contains("\t") {
                let cols = rawLine.split(separator: "\t", omittingEmptySubsequences: false).map {
                    String($0).trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if cols.count >= 5, !cols[0].isEmpty {
                    let item = ContainerItem(
                        id: cols[0],
                        name: cols[1].isEmpty ? cols[0] : cols[1],
                        image: cols[2],
                        state: cols[3],
                        status: cols[4],
                        ports: cols.count > 5 ? cols[5] : "",
                        runtime: runtime ?? .docker
                    )
                    items.append(item)
                    continue
                }
            }
            diagnosticLines.append(trimmed)
        }

        let errorMessage = (items.isEmpty && !diagnosticLines.isEmpty)
            ? diagnosticLines.joined(separator: "\n")
            : nil
        return ContainerProbeResult(runtime: runtime, items: items, errorMessage: errorMessage)
    }

    public static func parseContainerOutput(_ raw: String) -> (runtime: ContainerRuntime?, items: [ContainerItem]) {
        let parsed = parseContainerProbeResult(raw)
        return (parsed.runtime, parsed.items)
    }

    public static func containerActionCommand(runtime: ContainerRuntime, id: String, action: ContainerAction) -> String? {
        guard isValidContainerID(id) else { return nil }
        return "\(runtime.rawValue) \(action.rawValue) \(posixSingleQuoted(id)) 2>&1"
    }

    public static func containerLogsCommand(runtime: ContainerRuntime, id: String, tail: Int = 200) -> String? {
        guard isValidContainerID(id) else { return nil }
        let clampedTail = min(max(1, tail), 2000)
        return "\(runtime.rawValue) logs --tail \(clampedTail) \(posixSingleQuoted(id)) 2>&1"
    }

    public static func containerExecCommand(runtime: ContainerRuntime, id: String) -> String? {
        guard isValidContainerID(id) else { return nil }
        return "\(runtime.rawValue) exec -it \(posixSingleQuoted(id)) /bin/sh -c 'command -v bash >/dev/null 2>&1 && exec bash || exec sh'"
    }

    /// Dynamically lists loaded systemd services on Linux hosts.
    public static let systemdDynamicProbeCommand = """
    LC_ALL=C; export LC_ALL
    if command -v systemctl >/dev/null 2>&1; then
        systemctl list-units --type=service --all --no-pager --no-legend --plain 2>/dev/null | head -120
    fi
    """

    public static func parseSystemdDynamicOutput(_ raw: String) -> [SystemdServiceItem] {
        var items: [SystemdServiceItem] = []
        var seen: Set<String> = []
        for rawLine in raw.components(separatedBy: .newlines) {
            var trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("●") {
                trimmed = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
            }
            if trimmed.isEmpty || trimmed.hasPrefix("UNIT ") || trimmed.hasPrefix("---") { continue }
            let parts = trimmed.split(whereSeparator: { $0.isWhitespace })
            guard parts.count >= 4 else { continue }
            var unit = String(parts[0])
            if unit.hasSuffix(".service") {
                unit = String(unit.dropLast(".service".count))
            }
            guard !unit.isEmpty, isValidSystemdUnitName(unit), seen.insert(unit).inserted else { continue }
            let activeState = String(parts[2]).lowercased()
            let subState = String(parts[3]).lowercased()
            items.append(SystemdServiceItem(name: unit, activeState: activeState, subState: subState))
        }
        return items.sorted { lhs, rhs in
            let lhsPriority = (lhs.activeState == "failed" ? 0 : (lhs.isRunning ? 1 : 2))
            let rhsPriority = (rhs.activeState == "failed" ? 0 : (rhs.isRunning ? 1 : 2))
            if lhsPriority != rhsPriority { return lhsPriority < rhsPriority }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    public static func systemdActionCommand(unit: String, action: SystemdServiceAction) -> String? {
        let trimmed = unit.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidSystemdUnitName(trimmed) else { return nil }
        let probeItem = SystemdServiceItem(name: trimmed, activeState: "active")
        if action == .stop && probeItem.isProtectedForStop {
            return nil
        }
        return "systemctl \(action.rawValue) \(posixSingleQuoted(trimmed)) 2>&1"
    }

    public static func systemdJournalCommand(unit: String, lines: Int = 100) -> String? {
        let trimmed = unit.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidSystemdUnitName(trimmed) else { return nil }
        let clamped = min(max(1, lines), 1000)
        return "journalctl -u \(posixSingleQuoted(trimmed)) -n \(clamped) --no-pager 2>&1"
    }

    // MARK: - Container Stats, Compose Stacks, Systemd Unit Status/Cat & OpenRC Fallback (v1.31.0)

    public static func systemdStatusCommand(unit: String) -> String? {
        let trimmed = unit.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidSystemdUnitName(trimmed) else { return nil }
        return "systemctl status \(posixSingleQuoted(trimmed)) --no-pager -n 30 2>&1"
    }

    public static func systemdCatCommand(unit: String) -> String? {
        let trimmed = unit.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidSystemdUnitName(trimmed) else { return nil }
        return "systemctl cat \(posixSingleQuoted(trimmed)) --no-pager 2>&1"
    }

    public static func containerStatsProbeCommand(runtime: ContainerRuntime) -> String {
        """
        LC_ALL=C; export LC_ALL
        \(runtime.rawValue) stats --no-stream --format '{{.ID}}\t{{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}\t{{.MemPerc}}\t{{.NetIO}}\t{{.BlockIO}}\t{{.PIDs}}' 2>/dev/null
        """
    }

    public static let containerStatsAutoProbeCommand = """
    LC_ALL=C; export LC_ALL
    if command -v docker >/dev/null 2>&1; then
        docker stats --no-stream --format '{{.ID}}\t{{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}\t{{.MemPerc}}\t{{.NetIO}}\t{{.BlockIO}}\t{{.PIDs}}' 2>/dev/null
    elif command -v podman >/dev/null 2>&1; then
        podman stats --no-stream --format '{{.ID}}\t{{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}\t{{.MemPerc}}\t{{.NetIO}}\t{{.BlockIO}}\t{{.PIDs}}' 2>/dev/null
    fi
    """

    public static func parseContainerStatsOutput(_ raw: String) -> [ContainerStatsItem] {
        var stats: [ContainerStatsItem] = []
        for rawLine in raw.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, rawLine.contains("\t") else { continue }
            let cols = rawLine.split(separator: "\t", omittingEmptySubsequences: false).map {
                String($0).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard cols.count >= 7 else { continue }
            let id = cols[0]
            let name = cols[1]
            if id.isEmpty && name.isEmpty { continue }
            if id.uppercased() == "CONTAINER ID" || id.uppercased() == "ID" { continue }

            let cpuText = cols[2]
            let memUsage = cols[3]
            let memPctText = cols[4]
            let netIO = cols[5]
            let blockIO = cols[6]
            let pids = cols.count > 7 ? cols[7] : ""

            let cpuVal = parsePercentValue(cpuText)
            let memVal = parsePercentValue(memPctText)
            stats.append(
                ContainerStatsItem(
                    containerIdOrName: id.isEmpty ? name : id,
                    name: name.isEmpty ? id : name,
                    cpuPercentText: cpuText,
                    cpuPercent: cpuVal,
                    memUsageText: memUsage,
                    memPercentText: memPctText,
                    memPercent: memVal,
                    netIOText: netIO,
                    blockIOText: blockIO,
                    pidsText: pids
                )
            )
        }
        return stats
    }

    public static func mergingStats(_ stats: [ContainerStatsItem], into containers: [ContainerItem]) -> [ContainerItem] {
        guard !stats.isEmpty else { return containers }
        return containers.map { container in
            var updated = container
            if let matched = stats.first(where: { stat in
                stat.containerIdOrName == container.id
                    || stat.containerIdOrName == container.shortId
                    || stat.name == container.name
                    || (!stat.containerIdOrName.isEmpty && (container.id.hasPrefix(stat.containerIdOrName) || stat.containerIdOrName.hasPrefix(container.shortId)))
            }) {
                updated.stats = matched
            }
            return updated
        }
    }

    private static func parsePercentValue(_ raw: String) -> Double {
        let clean = raw
            .replacingOccurrences(of: "%", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return Double(clean) ?? 0.0
    }

    public static let dockerComposeStacksProbeCommand = """
    LC_ALL=C; export LC_ALL
    if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
        docker compose ls -a --format json 2>/dev/null || docker compose ls -a 2>/dev/null
    elif command -v docker-compose >/dev/null 2>&1; then
        docker-compose ls 2>/dev/null
    fi
    """

    public static func parseDockerComposeStacksOutput(_ raw: String) -> [DockerComposeStackItem] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        if trimmed.hasPrefix("[") || trimmed.hasPrefix("{") {
            struct ComposeJSONRow: Decodable {
                let Name: String?
                let Status: String?
                let ConfigFiles: String?
                let name: String?
                let status: String?
                let configFiles: String?
            }
            if let data = trimmed.data(using: .utf8) {
                if let array = try? JSONDecoder().decode([ComposeJSONRow].self, from: data) {
                    return array.compactMap { row in
                        let name = (row.Name ?? row.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        let status = (row.Status ?? row.status ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        let configs = (row.ConfigFiles ?? row.configFiles ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !name.isEmpty else { return nil }
                        return DockerComposeStackItem(name: name, status: status, configFiles: configs)
                    }
                }
                if let single = try? JSONDecoder().decode(ComposeJSONRow.self, from: data),
                   let name = (single.Name ?? single.name)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !name.isEmpty {
                    return [DockerComposeStackItem(
                        name: name,
                        status: (single.Status ?? single.status ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                        configFiles: (single.ConfigFiles ?? single.configFiles ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    )]
                }
            }
        }

        // Fallback tabular output: NAME  STATUS  CONFIG FILES
        var stacks: [DockerComposeStackItem] = []
        var seen: Set<String> = []
        for rawLine in raw.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let upper = line.uppercased()
            if upper.hasPrefix("NAME ") && upper.contains("STATUS") { continue }

            let cols: [String]
            if line.contains("\t") {
                cols = line.split(separator: "\t").map { String($0).trimmingCharacters(in: .whitespaces) }
            } else {
                cols = line.components(separatedBy: "  ")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
            }
            guard cols.count >= 2, !cols[0].isEmpty, seen.insert(cols[0]).inserted else { continue }
            stacks.append(DockerComposeStackItem(
                name: cols[0],
                status: cols[1],
                configFiles: cols.count > 2 ? cols[2] : ""
            ))
        }
        return stacks
    }

    public static let openRCServicesProbeCommand = """
    LC_ALL=C; export LC_ALL
    if command -v rc-status >/dev/null 2>&1; then
        rc-status -a 2>/dev/null || rc-status 2>/dev/null
    fi
    """

    public static func parseOpenRCOutput(_ raw: String) -> [SystemdServiceItem] {
        var items: [SystemdServiceItem] = []
        var seen: Set<String> = []
        for rawLine in raw.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if trimmed.hasPrefix("Runlevel:") || trimmed.hasPrefix("Dynamic Runlevel:") {
                continue
            }
            guard let openBracket = trimmed.lastIndex(of: "["),
                  let closeBracket = trimmed.lastIndex(of: "]"),
                  openBracket < closeBracket else {
                continue
            }
            let serviceName = String(trimmed[..<openBracket]).trimmingCharacters(in: .whitespacesAndNewlines)
            let stateText = String(trimmed[trimmed.index(after: openBracket)..<closeBracket])
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            guard !serviceName.isEmpty,
                  isValidSystemdUnitName(serviceName),
                  seen.insert(serviceName).inserted else {
                continue
            }

            let activeState: String
            switch stateText {
            case "started", "active", "running":
                activeState = "active"
            case "crashed", "failed", "error":
                activeState = "failed"
            case "starting":
                activeState = "activating"
            default:
                activeState = "inactive"
            }
            items.append(SystemdServiceItem(name: serviceName, activeState: activeState, subState: "openrc (\(stateText))"))
        }
        return items.sorted { lhs, rhs in
            let lhsPriority = (lhs.activeState == "failed" ? 0 : (lhs.isRunning ? 1 : 2))
            let rhsPriority = (rhs.activeState == "failed" ? 0 : (rhs.isRunning ? 1 : 2))
            if lhsPriority != rhsPriority { return lhsPriority < rhsPriority }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    public static func openRCActionCommand(unit: String, action: SystemdServiceAction) -> String? {
        let trimmed = unit.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidSystemdUnitName(trimmed) else { return nil }
        let probeItem = SystemdServiceItem(name: trimmed, activeState: "active")
        if action == .stop && probeItem.isProtectedForStop {
            return nil
        }
        return "rc-service \(posixSingleQuoted(trimmed)) \(action.rawValue) 2>&1"
    }
    
    // Previous CPU state for calculating deltas: (idle, total)
    public struct CpuTickState: Sendable {
        public let idle: UInt64
        public let total: UInt64
        public init(idle: UInt64 = 0, total: UInt64 = 0) {
            self.idle = idle
            self.total = total
        }
    }
    
    // Previous Network state for calculating deltas: (rxBytes, txBytes, timestamp, remoteUptime, smoothedRates)
    public struct NetTickState: Sendable {
        public let rx: UInt64
        public let tx: UInt64
        public let timestamp: Date
        public let remoteUptime: Double
        public let smoothedRxRate: Double
        public let smoothedTxRate: Double
        public init(
            rx: UInt64 = 0,
            tx: UInt64 = 0,
            timestamp: Date = Date(),
            remoteUptime: Double = 0,
            smoothedRxRate: Double = 0,
            smoothedTxRate: Double = 0
        ) {
            self.rx = rx
            self.tx = tx
            self.timestamp = timestamp
            self.remoteUptime = remoteUptime
            self.smoothedRxRate = smoothedRxRate
            self.smoothedTxRate = smoothedTxRate
        }
    }

    // Previous Disk I/O state for calculating deltas from `/proc/diskstats`
    public struct DiskIOTickState: Sendable {
        public let sectorsRead: UInt64
        public let sectorsWritten: UInt64
        public let readsCompleted: UInt64
        public let writesCompleted: UInt64
        public let timestamp: Date
        public let remoteUptime: Double
        public let smoothedReadBytesPerSec: Double
        public let smoothedWriteBytesPerSec: Double
        public let deviceCount: Int

        public init(
            sectorsRead: UInt64 = 0,
            sectorsWritten: UInt64 = 0,
            readsCompleted: UInt64 = 0,
            writesCompleted: UInt64 = 0,
            timestamp: Date = Date(),
            remoteUptime: Double = 0,
            smoothedReadBytesPerSec: Double = 0,
            smoothedWriteBytesPerSec: Double = 0,
            deviceCount: Int = 0
        ) {
            self.sectorsRead = sectorsRead
            self.sectorsWritten = sectorsWritten
            self.readsCompleted = readsCompleted
            self.writesCompleted = writesCompleted
            self.timestamp = timestamp
            self.remoteUptime = remoteUptime
            self.smoothedReadBytesPerSec = smoothedReadBytesPerSec
            self.smoothedWriteBytesPerSec = smoothedWriteBytesPerSec
            self.deviceCount = deviceCount
        }
    }

    private static let virtualFilesystems: Set<String> = [
        "tmpfs", "devtmpfs", "overlay", "squashfs", "proc", "sysfs",
        "udev", "devfs", "cgroup", "cgroup2", "pstore", "bpf",
        "tracefs", "debugfs", "securityfs", "fusectl", "configfs",
        "hugetlbfs", "mqueue", "ramfs", "devpts", "autofs", "efivarfs",
        "binfmt_misc", "nsfs", "rpc_pipefs", "none"
    ]

    /// Auto-detects Linux vs macOS and parses accordingly
    public func parseOutput(
        _ raw: String,
        prevCpu: inout CpuTickState?,
        prevNet: inout NetTickState?
    ) -> ServerMetricsSnapshot {
        var ignoredDiskIO: DiskIOTickState? = nil
        return parseOutput(raw, prevCpu: &prevCpu, prevNet: &prevNet, prevDiskIO: &ignoredDiskIO, staticInfo: nil)
    }

    /// Auto-detects Linux vs macOS and parses with optional disk I/O tick state and cached static host metadata.
    public func parseOutput(
        _ raw: String,
        prevCpu: inout CpuTickState?,
        prevNet: inout NetTickState?,
        prevDiskIO: inout DiskIOTickState?,
        staticInfo: StaticHostInfo? = nil
    ) -> ServerMetricsSnapshot {
        if raw.contains("CPU usage:") || raw.contains("PhysMem:") {
            return parseMacOSOutput(raw, prevNet: &prevNet, staticInfo: staticInfo)
        } else {
            return parseLinuxOutput(raw, prevCpu: &prevCpu, prevNet: &prevNet, prevDiskIO: &prevDiskIO, staticInfo: staticInfo)
        }
    }
    
    /// Parse macOS probe stdout into ServerMetricsSnapshot
    public func parseMacOSOutput(
        _ raw: String,
        prevNet: inout NetTickState?,
        staticInfo: StaticHostInfo? = nil
    ) -> ServerMetricsSnapshot {
        var cpuPercent = 0.0
        var cpuCores = staticInfo?.cpuCores ?? 0
        if cpuCores <= 0 { cpuCores = 8 }
        var cpuModel = staticInfo?.cpuModel ?? ""
        var memTotal: UInt64 = 0
        var memUsed: UInt64 = 0
        var swapTotal: UInt64 = 0
        var swapUsed: UInt64 = 0
        var netRxTotal: UInt64 = 0
        var netTxTotal: UInt64 = 0
        var diskType = staticInfo?.diskType ?? ""
        var isSSD = staticInfo?.isSSD ?? true
        var parsedDiskRows: [(filesystem: String, mountPoint: String, totalBytes: UInt64, usedBytes: UInt64)] = []
        var load1 = 0.0
        var load5 = 0.0
        var load15 = 0.0
        var uptime: UInt64 = 0
        var topProcesses: [ProcessMetricItem] = []
        
        var currentSection = ""
        
        for rawLine in raw.split(separator: "\n", omittingEmptySubsequences: true) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            
            if trimmed.hasPrefix("---") && trimmed.hasSuffix("---") {
                currentSection = trimmed
                continue
            }
            
            if currentSection == "---CPUMODEL---" {
                if cpuModel.isEmpty || cpuModel == (staticInfo?.cpuModel ?? "") {
                    cpuModel = trimmed
                }
                continue
            }
            
            if currentSection == "---DISKTYPE---" {
                diskType = trimmed
                isSSD = !trimmed.contains("HDD")
                continue
            }
            
            if trimmed.hasPrefix("CPU usage:") {
                if let idleRange = trimmed.range(of: "% idle") {
                    let beforeIdle = trimmed[..<idleRange.lowerBound]
                    if let lastSpace = beforeIdle.lastIndex(of: " ") {
                        let idleStr = beforeIdle[lastSpace...].trimmingCharacters(in: .whitespaces)
                        if let idleVal = Double(idleStr) {
                            cpuPercent = max(0.0, min(100.0, 100.0 - idleVal))
                        }
                    }
                }
            } else if trimmed.hasPrefix("PhysMem:") {
                memUsed = parseMemUnit(trimmed, keyword: "used")
                let unused = parseMemUnit(trimmed, keyword: "unused")
                memTotal = memUsed + unused
            } else if currentSection == "---SWAP---" || (trimmed.contains("total =") && trimmed.contains("used =")) {
                swapTotal = parseSwapKeyword(trimmed, keyword: "total =")
                swapUsed = parseSwapKeyword(trimmed, keyword: "used =")
            } else if currentSection == "---CORES---" {
                if let c = Int(trimmed), c > 0 {
                    cpuCores = c
                }
            } else if currentSection == "---DF---" {
                if let row = Self.parseDFLine(String(rawLine), isMacOS: true) {
                    parsedDiskRows.append(row)
                }
            } else if currentSection == "---UPTIME---" {
                if let loadRange = trimmed.range(of: "load averages:") ?? trimmed.range(of: "load average:") {
                    let loadsStr = trimmed[loadRange.upperBound...].trimmingCharacters(in: .whitespaces)
                    let loads = loadsStr.split(separator: " ", omittingEmptySubsequences: true)
                    if loads.count >= 3 {
                        load1 = Double(loads[0].replacingOccurrences(of: ",", with: "")) ?? 0.0
                        load5 = Double(loads[1].replacingOccurrences(of: ",", with: "")) ?? 0.0
                        load15 = Double(loads[2].replacingOccurrences(of: ",", with: "")) ?? 0.0
                    }
                }
                uptime = parseMacOSUptime(trimmed)
            } else if currentSection == "---NET---" {
                let parts = trimmed.split(whereSeparator: { $0.isWhitespace })
                if parts.count >= 10 {
                    let rxIdx = parts.count >= 11 ? parts.count - 5 : 6
                    let txIdx = parts.count >= 11 ? parts.count - 2 : 9
                    netRxTotal = UInt64(parts[rxIdx]) ?? 0
                    netTxTotal = UInt64(parts[txIdx]) ?? 0
                }
            } else if currentSection == "---TOP---" {
                let parts = trimmed.split(whereSeparator: { $0.isWhitespace })
                if parts.count >= 5 {
                    if parts[0] == "PID" || parts[0] == "pid" { continue }
                    if let pid = Int(parts[0]),
                       let cpu = Double(parts[2]),
                       let mem = Double(parts[3]) {
                        let user = String(parts[1])
                        let cmd = parts.dropFirst(4).joined(separator: " ")
                        topProcesses.append(ProcessMetricItem(pid: pid, user: user, cpuPercent: cpu, memPercent: mem, command: cmd))
                    }
                }
            }
        }
        
        var rxRate = 0.0
        var txRate = 0.0
        let now = Date()
        if let prevN = prevNet {
            let dt = now.timeIntervalSince(prevN.timestamp)
            if dt > 0.1 && netRxTotal >= prevN.rx && netTxTotal >= prevN.tx {
                let rawRx = Double(netRxTotal - prevN.rx) / dt
                let rawTx = Double(netTxTotal - prevN.tx) / dt
                rxRate = prevN.smoothedRxRate > 0 ? (rawRx * 0.72 + prevN.smoothedRxRate * 0.28) : rawRx
                txRate = prevN.smoothedTxRate > 0 ? (rawTx * 0.72 + prevN.smoothedTxRate * 0.28) : rawTx
            }
        }
        prevNet = NetTickState(
            rx: netRxTotal,
            tx: netTxTotal,
            timestamp: now,
            remoteUptime: 0,
            smoothedRxRate: rxRate,
            smoothedTxRate: txRate
        )
        
        if cpuModel.isEmpty {
            cpuModel = "Apple Silicon"
        }
        if diskType.isEmpty {
            diskType = "NVMe SSD"
            isSSD = true
        }
        
        let (partitions, rootRow) = Self.finalizeDiskPartitions(
            parsedDiskRows,
            defaultFilesystem: "/dev/disk3s1s1",
            isSSD: isSSD,
            diskType: diskType
        )
        
        return ServerMetricsSnapshot(
            timestamp: now,
            cpuUsagePercent: cpuPercent,
            cpuCores: cpuCores,
            cpuModel: cpuModel,
            memoryTotalBytes: memTotal,
            memoryUsedBytes: memUsed,
            memoryCachedBytes: 0,
            swapTotalBytes: swapTotal,
            swapUsedBytes: swapUsed,
            networkRxBytesPerSec: rxRate,
            networkTxBytesPerSec: txRate,
            diskTotalBytes: rootRow.totalBytes,
            diskUsedBytes: rootRow.usedBytes,
            diskDevice: parsedDiskRows.isEmpty ? "" : rootRow.filesystem,
            diskMountPoint: rootRow.mountPoint,
            diskType: diskType,
            isSSD: isSSD,
            disks: partitions,
            loadAvg1m: load1,
            loadAvg5m: load5,
            loadAvg15m: load15,
            uptimeSeconds: uptime,
            topProcesses: topProcesses,
            osName: staticInfo?.osName.isEmpty == false ? staticInfo?.osName : nil,
            architecture: staticInfo?.architecture.isEmpty == false ? staticInfo?.architecture : nil
        )
    }
    
    private func parseMemUnit(_ text: String, keyword: String) -> UInt64 {
        guard let range = text.range(of: keyword) else { return 0 }
        let sub = text[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
        var numStr = ""
        var unit = "M"
        for char in sub.reversed() {
            if char.isWhitespace || char == "(" || char == "," {
                if !numStr.isEmpty { break }
            } else if char == "G" || char == "g" {
                unit = "G"
            } else if char == "M" || char == "m" {
                unit = "M"
            } else if char == "K" || char == "k" {
                unit = "K"
            } else if char.isNumber || char == "." {
                numStr.insert(char, at: numStr.startIndex)
            }
        }
        guard let val = Double(numStr) else { return 0 }
        switch unit {
        case "G": return UInt64(val * 1024 * 1024 * 1024)
        case "M": return UInt64(val * 1024 * 1024)
        case "K": return UInt64(val * 1024)
        default: return UInt64(val)
        }
    }
    
    private func parseMacOSUptime(_ text: String) -> UInt64 {
        guard let upRange = text.range(of: "up ") else { return 0 }
        let afterUp = text[upRange.upperBound...]
        let uptimeBody: Substring
        if let usersRange = afterUp.range(of: " user") {
            let beforeUsers = afterUp[..<usersRange.lowerBound]
            if let lastComma = beforeUsers.lastIndex(of: ",") {
                uptimeBody = beforeUsers[..<lastComma]
            } else {
                uptimeBody = beforeUsers
            }
        } else if let loadRange = afterUp.range(of: "load average") {
            uptimeBody = afterUp[..<loadRange.lowerBound]
        } else {
            uptimeBody = afterUp
        }
        var daysSec: UInt64 = 0
        var subDaySec: UInt64 = 0
        for rawPart in uptimeBody.split(separator: ",") {
            let part = rawPart.trimmingCharacters(in: .whitespaces)
            if part.contains("day") {
                let d = part.split(whereSeparator: { !$0.isNumber }).compactMap { UInt64($0) }.first ?? 0
                daysSec += d * 86400
            } else if part.contains("hr") {
                let h = part.split(whereSeparator: { !$0.isNumber }).compactMap { UInt64($0) }.first ?? 0
                subDaySec += h * 3600
            } else if part.contains("min") {
                let m = part.split(whereSeparator: { !$0.isNumber }).compactMap { UInt64($0) }.first ?? 0
                subDaySec += m * 60
            } else if part.contains("sec") {
                let s = part.split(whereSeparator: { !$0.isNumber }).compactMap { UInt64($0) }.first ?? 0
                subDaySec += s
            } else if part.contains(":") {
                let hm = part.split(separator: ":").compactMap { UInt64($0.trimmingCharacters(in: .whitespaces)) }
                if hm.count == 2 {
                    subDaySec += hm[0] * 3600 + hm[1] * 60
                }
            }
        }
        return daysSec + subDaySec
    }
    
    private static let virtualFilesystemBytes: [[UInt8]] = [
        Array("tmpfs".utf8), Array("devtmpfs".utf8), Array("overlay".utf8), Array("squashfs".utf8),
        Array("proc".utf8), Array("sysfs".utf8), Array("udev".utf8), Array("devfs".utf8),
        Array("cgroup".utf8), Array("cgroup2".utf8), Array("pstore".utf8), Array("bpf".utf8),
        Array("tracefs".utf8), Array("debugfs".utf8), Array("securityfs".utf8), Array("fusectl".utf8),
        Array("configfs".utf8), Array("hugetlbfs".utf8), Array("mqueue".utf8), Array("ramfs".utf8),
        Array("devpts".utf8), Array("autofs".utf8), Array("efivarfs".utf8), Array("binfmt_misc".utf8),
        Array("nsfs".utf8), Array("rpc_pipefs".utf8), Array("none".utf8)
    ]

    @inline(__always)
    private static func sliceString(_ buf: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int) -> String {
        String(decoding: UnsafeBufferPointer(rebasing: buf[start..<end]), as: UTF8.self)
    }

    @inline(__always)
    private static func trimASCIIBytes(_ buf: UnsafeBufferPointer<UInt8>, _ start: inout Int, _ end: inout Int) {
        while start < end {
            let b = buf[start]
            if b == 0x20 || b == 0x09 || b == 0x0D { start &+= 1 } else { break }
        }
        while end > start {
            let b = buf[end &- 1]
            if b == 0x20 || b == 0x09 || b == 0x0D { end &-= 1 } else { break }
        }
    }

    @inline(__always)
    private static func nextASCIIToken(_ buf: UnsafeBufferPointer<UInt8>, pos: inout Int, end: Int) -> (Int, Int)? {
        while pos < end {
            let b = buf[pos]
            if b == 0x20 || b == 0x09 || b == 0x0D { pos &+= 1 } else { break }
        }
        guard pos < end else { return nil }
        let tokStart = pos
        while pos < end {
            let b = buf[pos]
            if b == 0x20 || b == 0x09 || b == 0x0D { break }
            pos &+= 1
        }
        return (tokStart, pos)
    }

    @inline(__always)
    private static func nextNetToken(_ buf: UnsafeBufferPointer<UInt8>, pos: inout Int, end: Int) -> (Int, Int)? {
        while pos < end {
            let b = buf[pos]
            if b == 0x20 || b == 0x09 || b == 0x0D || b == 0x3A { pos &+= 1 } else { break }
        }
        guard pos < end else { return nil }
        let tokStart = pos
        while pos < end {
            let b = buf[pos]
            if b == 0x20 || b == 0x09 || b == 0x0D || b == 0x3A { break }
            pos &+= 1
        }
        return (tokStart, pos)
    }

    @inline(__always)
    private static func parseASCIIUInt64(_ buf: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int) -> UInt64? {
        guard start < end else { return nil }
        var value: UInt64 = 0
        var i = start
        if end - start > 19 {
            return UInt64(sliceString(buf, start, end))
        }
        while i < end {
            let d = buf[i] &- 48
            if d > 9 { return nil }
            value = value &* 10 &+ UInt64(d)
            i &+= 1
        }
        return value
    }

    @inline(__always)
    private static func bytesEqual(_ buf: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int, _ target: StaticString) -> Bool {
        let len = target.utf8CodeUnitCount
        guard end - start == len else { return false }
        return target.withUTF8Buffer { tBuf in
            for i in 0..<len {
                if buf[start &+ i] != tBuf[i] { return false }
            }
            return true
        }
    }

    @inline(__always)
    private static func bytesHasPrefix(_ buf: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int, _ prefix: StaticString) -> Bool {
        let len = prefix.utf8CodeUnitCount
        guard end - start >= len else { return false }
        return prefix.withUTF8Buffer { pBuf in
            for i in 0..<len {
                if buf[start &+ i] != pBuf[i] { return false }
            }
            return true
        }
    }

    @inline(__always)
    private static func isVirtualFilesystemBytes(_ buf: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int) -> Bool {
        let len = end - start
        for vfs in virtualFilesystemBytes {
            if vfs.count != len { continue }
            var match = true
            for i in 0..<len {
                var b = buf[start &+ i]
                if b >= 65 && b <= 90 { b &+= 32 }
                if b != vfs[i] { match = false; break }
            }
            if match { return true }
        }
        return false
    }

    /// Parse Linux probe stdout into ServerMetricsSnapshot (preserving 2-inout signature for callers/benchmarks)
    public func parseLinuxOutput(
        _ raw: String,
        prevCpu: inout CpuTickState?,
        prevNet: inout NetTickState?
    ) -> ServerMetricsSnapshot {
        var ignoredDiskIO: DiskIOTickState? = nil
        return parseLinuxOutput(raw, prevCpu: &prevCpu, prevNet: &prevNet, prevDiskIO: &ignoredDiskIO, staticInfo: nil)
    }

    /// Parse Linux probe stdout into ServerMetricsSnapshot with optional disk I/O delta tracking & cached static metadata.
    public func parseLinuxOutput(
        _ raw: String,
        prevCpu: inout CpuTickState?,
        prevNet: inout NetTickState?,
        prevDiskIO: inout DiskIOTickState?,
        staticInfo: StaticHostInfo? = nil
    ) -> ServerMetricsSnapshot {
        var mutableRaw = raw
        var nextCpu = prevCpu
        var nextNet = prevNet
        var nextDiskIO = prevDiskIO

        let snapshot = mutableRaw.withUTF8 { buf -> ServerMetricsSnapshot in
            var cpuPercent = 0.0
            var cpuCores = 0
            var cpuModel = staticInfo?.cpuModel ?? ""
            var memTotal: UInt64 = 0
            var memAvailable: UInt64 = 0
            var memFree: UInt64 = 0
            var memBuffers: UInt64 = 0
            var memCached: UInt64 = 0
            var swapTotal: UInt64 = 0
            var swapFree: UInt64 = 0
            var netRxTotal: UInt64 = 0
            var netTxTotal: UInt64 = 0
            var diskType = staticInfo?.diskType ?? ""
            var isSSD = staticInfo?.isSSD ?? true
            var parsedDiskRows: [(filesystem: String, mountPoint: String, totalBytes: UInt64, usedBytes: UInt64)] = []
            var load1 = 0.0
            var load5 = 0.0
            var load15 = 0.0
            var uptime: UInt64 = 0
            var uptimeExact: Double = 0.0
            var topProcesses: [ProcessMetricItem] = []
            var gpus: [GPUMetricItem] = []

            var wholeDiskCount = 0
            var wholeReads: UInt64 = 0
            var wholeSectorsRead: UInt64 = 0
            var wholeWrites: UInt64 = 0
            var wholeSectorsWritten: UInt64 = 0
            var partDiskCount = 0
            var partReads: UInt64 = 0
            var partSectorsRead: UInt64 = 0
            var partWrites: UInt64 = 0
            var partSectorsWritten: UInt64 = 0

            enum Section {
                case root, cpuModel, diskType, diskStats, gpu, top, df, uptime, load, other
            }
            var section: Section = .root

            let totalBytes = buf.count
            var cursor = 0
            while cursor < totalBytes {
                var lineEnd = cursor
                while lineEnd < totalBytes && buf[lineEnd] != 0x0A {
                    lineEnd &+= 1
                }
                var s = cursor
                var e = lineEnd
                cursor = lineEnd &+ 1

                Self.trimASCIIBytes(buf, &s, &e)
                guard s < e else { continue }

                let len = e &- s
                if len >= 6
                    && buf[s] == 0x2D && buf[s &+ 1] == 0x2D && buf[s &+ 2] == 0x2D
                    && buf[e &- 1] == 0x2D && buf[e &- 2] == 0x2D && buf[e &- 3] == 0x2D {
                    if Self.bytesEqual(buf, s, e, "---CPUMODEL---") { section = .cpuModel }
                    else if Self.bytesEqual(buf, s, e, "---DISKTYPE---") { section = .diskType }
                    else if Self.bytesEqual(buf, s, e, "---DISKSTATS---") { section = .diskStats }
                    else if Self.bytesEqual(buf, s, e, "---GPU---") { section = .gpu }
                    else if Self.bytesEqual(buf, s, e, "---TOP---") { section = .top }
                    else if Self.bytesEqual(buf, s, e, "---DF---") { section = .df }
                    else if Self.bytesEqual(buf, s, e, "---UPTIME---") { section = .uptime }
                    else if Self.bytesEqual(buf, s, e, "---LOAD---") { section = .load }
                    else { section = .other }
                    continue
                }

                switch section {
                case .cpuModel:
                    if cpuModel.isEmpty || cpuModel == (staticInfo?.cpuModel ?? "") {
                        cpuModel = Self.sliceString(buf, s, e)
                    }
                case .diskType:
                    let str = Self.sliceString(buf, s, e)
                    diskType = str
                    isSSD = !str.contains("HDD")
                case .diskStats:
                    var p = s
                    guard Self.nextASCIIToken(buf, pos: &p, end: e) != nil,
                          Self.nextASCIIToken(buf, pos: &p, end: e) != nil,
                          let dev = Self.nextASCIIToken(buf, pos: &p, end: e),
                          let tReads = Self.nextASCIIToken(buf, pos: &p, end: e),
                          Self.nextASCIIToken(buf, pos: &p, end: e) != nil,
                          let tSecRead = Self.nextASCIIToken(buf, pos: &p, end: e),
                          Self.nextASCIIToken(buf, pos: &p, end: e) != nil,
                          let tWrites = Self.nextASCIIToken(buf, pos: &p, end: e),
                          Self.nextASCIIToken(buf, pos: &p, end: e) != nil,
                          let tSecWritten = Self.nextASCIIToken(buf, pos: &p, end: e),
                          let reads = Self.parseASCIIUInt64(buf, tReads.0, tReads.1),
                          let secRead = Self.parseASCIIUInt64(buf, tSecRead.0, tSecRead.1),
                          let writes = Self.parseASCIIUInt64(buf, tWrites.0, tWrites.1),
                          let secWritten = Self.parseASCIIUInt64(buf, tSecWritten.0, tSecWritten.1) else {
                        continue
                    }
                    if Self.isIgnoredDiskStatDeviceBytes(buf, dev.0, dev.1) { continue }
                    if Self.isWholeBlockDeviceBytes(buf, dev.0, dev.1) {
                        wholeDiskCount &+= 1
                        wholeReads &+= reads
                        wholeSectorsRead &+= secRead
                        wholeWrites &+= writes
                        wholeSectorsWritten &+= secWritten
                    } else {
                        partDiskCount &+= 1
                        partReads &+= reads
                        partSectorsRead &+= secRead
                        partWrites &+= writes
                        partSectorsWritten &+= secWritten
                    }
                case .gpu:
                    if let gpu = Self.parseNvidiaSMIBytes(buf, s, e) {
                        gpus.append(gpu)
                    }
                case .top:
                    var p = s
                    guard let t0 = Self.nextASCIIToken(buf, pos: &p, end: e),
                          let t1 = Self.nextASCIIToken(buf, pos: &p, end: e),
                          let t2 = Self.nextASCIIToken(buf, pos: &p, end: e),
                          let t3 = Self.nextASCIIToken(buf, pos: &p, end: e) else { continue }
                    if Self.bytesEqual(buf, t0.0, t0.1, "PID") || Self.bytesEqual(buf, t0.0, t0.1, "pid") { continue }
                    guard let pid = Int(Self.sliceString(buf, t0.0, t0.1)) else { continue }
                    if let t4 = Self.nextASCIIToken(buf, pos: &p, end: e) {
                        if let cpu = Double(Self.sliceString(buf, t2.0, t2.1)),
                           let mem = Double(Self.sliceString(buf, t3.0, t3.1)) {
                            let user = Self.sliceString(buf, t1.0, t1.1)
                            let cmd = Self.sliceString(buf, t4.0, e)
                            topProcesses.append(ProcessMetricItem(pid: pid, user: user, cpuPercent: cpu, memPercent: mem, command: cmd))
                        }
                    } else if Double(Self.sliceString(buf, t2.0, t2.1)) != nil {
                        let user = Self.sliceString(buf, t1.0, t1.1)
                        let cmd = Self.sliceString(buf, t3.0, t3.1)
                        topProcesses.append(ProcessMetricItem(pid: pid, user: user, cpuPercent: 0.0, memPercent: 0.0, command: cmd))
                    }
                case .df:
                    if let row = Self.parseDFBytes(buf, s, e, isMacOS: false) {
                        parsedDiskRows.append(row)
                    }
                case .uptime:
                    var p = s
                    if let t0 = Self.nextASCIIToken(buf, pos: &p, end: e),
                       let val = Double(Self.sliceString(buf, t0.0, t0.1)) {
                        uptime = UInt64(val)
                        uptimeExact = val
                    }
                case .load:
                    var p = s
                    if let t0 = Self.nextASCIIToken(buf, pos: &p, end: e),
                       let t1 = Self.nextASCIIToken(buf, pos: &p, end: e),
                       let t2 = Self.nextASCIIToken(buf, pos: &p, end: e) {
                        load1 = Double(Self.sliceString(buf, t0.0, t0.1)) ?? 0.0
                        load5 = Double(Self.sliceString(buf, t1.0, t1.1)) ?? 0.0
                        load15 = Double(Self.sliceString(buf, t2.0, t2.1)) ?? 0.0
                    }
                case .other:
                    continue
                case .root:
                    if len >= 4 && buf[s] == 0x63 && buf[s &+ 1] == 0x70 && buf[s &+ 2] == 0x75 { // "cpu"
                        let b3 = buf[s &+ 3]
                        if b3 == 0x20 || b3 == 0x09 {
                            var p = s &+ 4
                            if let t1 = Self.nextASCIIToken(buf, pos: &p, end: e),
                               let t2 = Self.nextASCIIToken(buf, pos: &p, end: e),
                               let t3 = Self.nextASCIIToken(buf, pos: &p, end: e),
                               let t4 = Self.nextASCIIToken(buf, pos: &p, end: e) {
                                let user = Self.parseASCIIUInt64(buf, t1.0, t1.1) ?? 0
                                let nice = Self.parseASCIIUInt64(buf, t2.0, t2.1) ?? 0
                                let system = Self.parseASCIIUInt64(buf, t3.0, t3.1) ?? 0
                                let idle = Self.parseASCIIUInt64(buf, t4.0, t4.1) ?? 0
                                let iowait = Self.nextASCIIToken(buf, pos: &p, end: e).flatMap { Self.parseASCIIUInt64(buf, $0.0, $0.1) } ?? 0
                                let irq = Self.nextASCIIToken(buf, pos: &p, end: e).flatMap { Self.parseASCIIUInt64(buf, $0.0, $0.1) } ?? 0
                                let softirq = Self.nextASCIIToken(buf, pos: &p, end: e).flatMap { Self.parseASCIIUInt64(buf, $0.0, $0.1) } ?? 0
                                let steal = Self.nextASCIIToken(buf, pos: &p, end: e).flatMap { Self.parseASCIIUInt64(buf, $0.0, $0.1) } ?? 0

                                let idleTime = idle &+ iowait
                                let nonIdleTime = user &+ nice &+ system &+ irq &+ softirq &+ steal
                                let totalTime = idleTime &+ nonIdleTime

                                if let prev = nextCpu, totalTime > prev.total, idleTime >= prev.idle {
                                    let totalDelta = totalTime - prev.total
                                    let idleDelta = idleTime - prev.idle
                                    if totalDelta > 0 && totalDelta >= idleDelta {
                                        cpuPercent = Double(totalDelta - idleDelta) / Double(totalDelta) * 100.0
                                    }
                                }
                                nextCpu = CpuTickState(idle: idleTime, total: totalTime)
                            }
                        } else if b3 >= 48 && b3 <= 57 {
                            cpuCores &+= 1
                        }
                    } else if Self.bytesHasPrefix(buf, s, e, "MemTotal:") {
                        memTotal = Self.parseMeminfoKbBytes(buf, s &+ 9, e)
                    } else if Self.bytesHasPrefix(buf, s, e, "MemAvailable:") {
                        memAvailable = Self.parseMeminfoKbBytes(buf, s &+ 13, e)
                    } else if Self.bytesHasPrefix(buf, s, e, "MemFree:") {
                        memFree = Self.parseMeminfoKbBytes(buf, s &+ 8, e)
                    } else if Self.bytesHasPrefix(buf, s, e, "Buffers:") {
                        memBuffers = Self.parseMeminfoKbBytes(buf, s &+ 8, e)
                    } else if Self.bytesHasPrefix(buf, s, e, "Cached:") {
                        memCached = Self.parseMeminfoKbBytes(buf, s &+ 7, e)
                    } else if Self.bytesHasPrefix(buf, s, e, "SwapTotal:") {
                        swapTotal = Self.parseMeminfoKbBytes(buf, s &+ 10, e)
                    } else if Self.bytesHasPrefix(buf, s, e, "SwapFree:") {
                        swapFree = Self.parseMeminfoKbBytes(buf, s &+ 9, e)
                    } else {
                        var colon = s
                        while colon < e && buf[colon] != 0x3A { colon &+= 1 }
                        if colon < e && Self.isTrackedLinuxNetworkInterfaceBytes(buf, s, colon) {
                            var p = colon &+ 1
                            if let rxTok = Self.nextNetToken(buf, pos: &p, end: e),
                               let rx = Self.parseASCIIUInt64(buf, rxTok.0, rxTok.1) {
                                // Skip 7 intermediate columns to reach tx_bytes (column index 9)
                                var ok = true
                                for _ in 0..<7 {
                                    if Self.nextNetToken(buf, pos: &p, end: e) == nil { ok = false; break }
                                }
                                if ok, let txTok = Self.nextNetToken(buf, pos: &p, end: e),
                                   let tx = Self.parseASCIIUInt64(buf, txTok.0, txTok.1) {
                                    netRxTotal &+= rx
                                    netTxTotal &+= tx
                                }
                            }
                        }
                    }
                }
            }

            if cpuCores == 0, let staticCores = staticInfo?.cpuCores, staticCores > 0 {
                cpuCores = staticCores
            }

            let memUsed: UInt64
            if memAvailable > 0 && memTotal >= memAvailable {
                memUsed = memTotal - memAvailable
            } else {
                memUsed = memTotal > (memFree + memBuffers + memCached) ? (memTotal - memFree - memBuffers - memCached) : 0
            }
            let swapUsed: UInt64 = swapTotal >= swapFree ? (swapTotal - swapFree) : 0

            var rxRate = 0.0
            var txRate = 0.0
            let now = Date()
            if let prevN = nextNet {
                let remoteDt = (uptimeExact > 0 && prevN.remoteUptime > 0) ? (uptimeExact - prevN.remoteUptime) : 0
                let dt = (remoteDt > 0.05 && remoteDt < 60.0) ? remoteDt : now.timeIntervalSince(prevN.timestamp)
                if dt > 0.05 && netRxTotal >= prevN.rx && netTxTotal >= prevN.tx {
                    let rawRx = Double(netRxTotal - prevN.rx) / dt
                    let rawTx = Double(netTxTotal - prevN.tx) / dt
                    rxRate = prevN.smoothedRxRate > 0 ? (rawRx * 0.72 + prevN.smoothedRxRate * 0.28) : rawRx
                    txRate = prevN.smoothedTxRate > 0 ? (rawTx * 0.72 + prevN.smoothedTxRate * 0.28) : rawTx
                }
            }
            nextNet = NetTickState(
                rx: netRxTotal,
                tx: netTxTotal,
                timestamp: now,
                remoteUptime: uptimeExact,
                smoothedRxRate: rxRate,
                smoothedTxRate: txRate
            )

            var diskIO: DiskIOMetric? = nil
            let activeDiskCount = wholeDiskCount > 0 ? wholeDiskCount : partDiskCount
            if activeDiskCount > 0 {
                let curReads = wholeDiskCount > 0 ? wholeReads : partReads
                let curSecRead = wholeDiskCount > 0 ? wholeSectorsRead : partSectorsRead
                let curWrites = wholeDiskCount > 0 ? wholeWrites : partWrites
                let curSecWritten = wholeDiskCount > 0 ? wholeSectorsWritten : partSectorsWritten

                var readBytesRate = 0.0
                var writeBytesRate = 0.0
                var readIOPS = 0.0
                var writeIOPS = 0.0
                if let prevD = nextDiskIO {
                    let remoteDt = (uptimeExact > 0 && prevD.remoteUptime > 0) ? (uptimeExact - prevD.remoteUptime) : 0
                    let dt = (remoteDt > 0.05 && remoteDt < 60.0) ? remoteDt : now.timeIntervalSince(prevD.timestamp)
                    if dt > 0.05 && curSecRead >= prevD.sectorsRead && curSecWritten >= prevD.sectorsWritten {
                        let rawR = Double(curSecRead - prevD.sectorsRead) * 512.0 / dt
                        let rawW = Double(curSecWritten - prevD.sectorsWritten) * 512.0 / dt
                        readBytesRate = prevD.smoothedReadBytesPerSec > 0 ? (rawR * 0.72 + prevD.smoothedReadBytesPerSec * 0.28) : rawR
                        writeBytesRate = prevD.smoothedWriteBytesPerSec > 0 ? (rawW * 0.72 + prevD.smoothedWriteBytesPerSec * 0.28) : rawW
                        if curReads >= prevD.readsCompleted {
                            readIOPS = Double(curReads - prevD.readsCompleted) / dt
                        }
                        if curWrites >= prevD.writesCompleted {
                            writeIOPS = Double(curWrites - prevD.writesCompleted) / dt
                        }
                        diskIO = DiskIOMetric(
                            readBytesPerSec: readBytesRate,
                            writeBytesPerSec: writeBytesRate,
                            readIOPS: readIOPS,
                            writeIOPS: writeIOPS,
                            deviceCount: activeDiskCount
                        )
                    }
                }
                nextDiskIO = DiskIOTickState(
                    sectorsRead: curSecRead,
                    sectorsWritten: curSecWritten,
                    readsCompleted: curReads,
                    writesCompleted: curWrites,
                    timestamp: now,
                    remoteUptime: uptimeExact,
                    smoothedReadBytesPerSec: readBytesRate,
                    smoothedWriteBytesPerSec: writeBytesRate,
                    deviceCount: activeDiskCount
                )
            }

            if cpuModel.isEmpty {
                cpuModel = "Linux Server"
            }

            let rootGuessFS = parsedDiskRows.first(where: { $0.mountPoint == "/" })?.filesystem ?? parsedDiskRows.first?.filesystem ?? ""
            if diskType.isEmpty {
                if rootGuessFS.contains("nvme") {
                    diskType = "NVMe SSD"
                    isSSD = true
                } else {
                    diskType = "SSD"
                    isSSD = true
                }
            }
            let (partitions, rootRow) = Self.finalizeDiskPartitions(
                parsedDiskRows,
                defaultFilesystem: "/dev/sda1",
                isSSD: isSSD,
                diskType: diskType
            )
            let resolvedDevice = parsedDiskRows.isEmpty ? "" : rootRow.filesystem

            return ServerMetricsSnapshot(
                timestamp: now,
                cpuUsagePercent: min(max(cpuPercent, 0.0), 100.0),
                cpuCores: max(cpuCores, 1),
                cpuModel: cpuModel,
                memoryTotalBytes: memTotal,
                memoryUsedBytes: memUsed,
                memoryCachedBytes: memCached,
                swapTotalBytes: swapTotal,
                swapUsedBytes: swapUsed,
                networkRxBytesPerSec: rxRate,
                networkTxBytesPerSec: txRate,
                diskTotalBytes: rootRow.totalBytes,
                diskUsedBytes: rootRow.usedBytes,
                diskDevice: resolvedDevice,
                diskMountPoint: rootRow.mountPoint,
                diskType: diskType,
                isSSD: isSSD,
                disks: partitions,
                loadAvg1m: load1,
                loadAvg5m: load5,
                loadAvg15m: load15,
                uptimeSeconds: uptime,
                topProcesses: topProcesses,
                osName: staticInfo?.osName.isEmpty == false ? staticInfo?.osName : nil,
                architecture: staticInfo?.architecture.isEmpty == false ? staticInfo?.architecture : nil,
                diskIO: diskIO,
                gpus: gpus.isEmpty ? nil : gpus
            )
        }

        prevCpu = nextCpu
        prevNet = nextNet
        prevDiskIO = nextDiskIO
        return snapshot
    }

    @inline(__always)
    private static func parseMeminfoKbBytes(_ buf: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int) -> UInt64 {
        var p = start
        if let tok = nextASCIIToken(buf, pos: &p, end: end),
           let kb = parseASCIIUInt64(buf, tok.0, tok.1) {
            return kb &* 1024
        }
        return 0
    }

    private static func parseDFBytes(
        _ buf: UnsafeBufferPointer<UInt8>,
        _ start: Int,
        _ end: Int,
        isMacOS: Bool
    ) -> (filesystem: String, mountPoint: String, totalBytes: UInt64, usedBytes: UInt64)? {
        var p = start
        guard let t0 = nextASCIIToken(buf, pos: &p, end: end),
              let t1 = nextASCIIToken(buf, pos: &p, end: end),
              let t2 = nextASCIIToken(buf, pos: &p, end: end),
              let t3 = nextASCIIToken(buf, pos: &p, end: end) else { return nil }
        if bytesEqual(buf, t0.0, t0.1, "Filesystem") || bytesEqual(buf, t0.0, t0.1, "filesystem") || bytesEqual(buf, t0.0, t0.1, "none") || bytesEqual(buf, t0.0, t0.1, "map") {
            return nil
        }

        let total1K: UInt64
        let used1K: UInt64
        let mountStart: Int
        let hasTypeCol: Bool
        if let t = parseASCIIUInt64(buf, t1.0, t1.1), let u = parseASCIIUInt64(buf, t2.0, t2.1) {
            total1K = t
            used1K = u
            hasTypeCol = false
            // Skip col 4 (Capacity%)
            _ = nextASCIIToken(buf, pos: &p, end: end)
            if isMacOS {
                var probePos = p
                if let tok5 = nextASCIIToken(buf, pos: &probePos, end: end),
                   let _ = parseASCIIUInt64(buf, tok5.0, tok5.1),
                   let tok6 = nextASCIIToken(buf, pos: &probePos, end: end),
                   let _ = parseASCIIUInt64(buf, tok6.0, tok6.1),
                   let tok7 = nextASCIIToken(buf, pos: &probePos, end: end),
                   tok7.1 > tok7.0,
                   buf[tok7.1 &- 1] == 0x25 { // '%' -> iused ifree %iused
                    p = probePos
                }
            }
            mountStart = nextASCIIToken(buf, pos: &p, end: end)?.0 ?? -1
        } else if let t = parseASCIIUInt64(buf, t2.0, t2.1),
                  let u = parseASCIIUInt64(buf, t3.0, t3.1),
                  nextASCIIToken(buf, pos: &p, end: end) != nil, // Avail
                  nextASCIIToken(buf, pos: &p, end: end) != nil, // Capacity%
                  let mStart = nextASCIIToken(buf, pos: &p, end: end)?.0 {
            total1K = t
            used1K = u
            hasTypeCol = true
            mountStart = mStart
        } else {
            return nil
        }

        guard total1K > 0 else { return nil }
        let isRootMount = mountStart >= 0 && (end - mountStart == 1) && buf[mountStart] == 0x2F

        if !isRootMount {
            if isVirtualFilesystemBytes(buf, t0.0, t0.1) { return nil }
            if hasTypeCol && isVirtualFilesystemBytes(buf, t1.0, t1.1) { return nil }
            if mountStart >= 0 {
                if bytesEqual(buf, mountStart, end, "/dev") || bytesHasPrefix(buf, mountStart, end, "/dev/")
                    || bytesEqual(buf, mountStart, end, "/proc") || bytesHasPrefix(buf, mountStart, end, "/proc/")
                    || bytesEqual(buf, mountStart, end, "/sys") || bytesHasPrefix(buf, mountStart, end, "/sys/")
                    || bytesHasPrefix(buf, mountStart, end, "/snap/") {
                    return nil
                }
                let mp = sliceString(buf, mountStart, end)
                if mp.contains("/docker/overlay2") { return nil }
                if isMacOS && (
                    mp == "/System/Volumes/VM"
                    || mp == "/System/Volumes/Preboot"
                    || mp == "/System/Volumes/Update"
                    || mp == "/System/Volumes/xarts"
                    || mp == "/System/Volumes/iSCPreboot"
                    || mp == "/System/Volumes/Hardware"
                ) {
                    return nil
                }
                return (sliceString(buf, t0.0, t0.1), mp, total1K * 1024, used1K * 1024)
            }
        }

        let mountPoint = mountStart >= 0 ? sliceString(buf, mountStart, end) : "/"
        return (sliceString(buf, t0.0, t0.1), mountPoint, total1K * 1024, used1K * 1024)
    }

    private static func isIgnoredDiskStatDeviceBytes(_ buf: UnsafeBufferPointer<UInt8>, _ s: Int, _ e: Int) -> Bool {
        bytesHasPrefix(buf, s, e, "loop")
            || bytesHasPrefix(buf, s, e, "ram")
            || bytesHasPrefix(buf, s, e, "zram")
            || bytesHasPrefix(buf, s, e, "sr")
            || bytesHasPrefix(buf, s, e, "fd")
    }

    private static func isWholeBlockDeviceBytes(_ buf: UnsafeBufferPointer<UInt8>, _ s: Int, _ e: Int) -> Bool {
        guard s < e else { return false }
        if bytesHasPrefix(buf, s, e, "nvme") || bytesHasPrefix(buf, s, e, "mmcblk") {
            var idx = e &- 1
            var sawTrailingDigit = false
            while idx > s && buf[idx] >= 48 && buf[idx] <= 57 {
                sawTrailingDigit = true
                idx &-= 1
            }
            if sawTrailingDigit && idx > s && buf[idx] == 0x70 { // 'p'
                let prev = buf[idx &- 1]
                if prev >= 48 && prev <= 57 {
                    return false
                }
            }
            return true
        }
        if bytesHasPrefix(buf, s, e, "sd") || bytesHasPrefix(buf, s, e, "vd") || bytesHasPrefix(buf, s, e, "xvd") || bytesHasPrefix(buf, s, e, "hd") {
            let last = buf[e &- 1]
            return !(last >= 48 && last <= 57)
        }
        if bytesHasPrefix(buf, s, e, "dm-") || bytesHasPrefix(buf, s, e, "md") {
            return false
        }
        let last = buf[e &- 1]
        return !(last >= 48 && last <= 57)
    }

    private static func parseNvidiaSMIBytes(_ buf: UnsafeBufferPointer<UInt8>, _ s: Int, _ e: Int) -> GPUMetricItem? {
        var fields: [(Int, Int)] = []
        fields.reserveCapacity(7)
        var start = s
        var i = s
        while i <= e {
            if i == e || buf[i] == 0x2C { // ','
                var fs = start
                var fe = i
                trimASCIIBytes(buf, &fs, &fe)
                fields.append((fs, fe))
                start = i &+ 1
            }
            i &+= 1
        }
        guard fields.count >= 5,
              let index = parseASCIIUInt64(buf, fields[0].0, fields[0].1).flatMap(Int.init(exactly:)) else {
            return nil
        }
        guard fields[1].0 < fields[1].1 else { return nil }
        let name = sliceString(buf, fields[1].0, fields[1].1)
        let util = Double(sliceString(buf, fields[2].0, fields[2].1)) ?? 0.0
        let memUsed = Double(sliceString(buf, fields[3].0, fields[3].1)) ?? 0.0
        let memTotal = Double(sliceString(buf, fields[4].0, fields[4].1)) ?? 0.0
        let temp = fields.count > 5 ? Double(sliceString(buf, fields[5].0, fields[5].1)) : nil
        let power = fields.count > 6 ? Double(sliceString(buf, fields[6].0, fields[6].1)) : nil
        return GPUMetricItem(
            index: index,
            name: name,
            utilizationPercent: util,
            memoryUsedMB: memUsed,
            memoryTotalMB: memTotal,
            temperatureCelsius: temp,
            powerDrawWatts: power
        )
    }

    @inline(__always)
    private static func isTrackedLinuxNetworkInterfaceBytes(_ buf: UnsafeBufferPointer<UInt8>, _ rawStart: Int, _ colon: Int) -> Bool {
        var s = rawStart
        var e = colon
        trimASCIIBytes(buf, &s, &e)
        guard s < e else { return false }
        let len = e &- s
        if len >= 3 && buf[s] == 0x65 && buf[s &+ 1] == 0x6E { // "en*"
            let b2 = buf[s &+ 2]
            if b2 == 0x73 || b2 == 0x70 || b2 == 0x6F || b2 == 0x78 || (b2 >= 48 && b2 <= 57) {
                return true
            }
        }
        return bytesHasPrefix(buf, s, e, "eth")
            || bytesHasPrefix(buf, s, e, "em")
            || bytesHasPrefix(buf, s, e, "bond")
            || bytesHasPrefix(buf, s, e, "wlan")
            || bytesHasPrefix(buf, s, e, "wlp")
            || bytesHasPrefix(buf, s, e, "venet")
            || bytesHasPrefix(buf, s, e, "vmbr")
            || bytesHasPrefix(buf, s, e, "ib")
            || bytesHasPrefix(buf, s, e, "br")
            || bytesHasPrefix(buf, s, e, "wg")
            || bytesHasPrefix(buf, s, e, "tun")
            || bytesHasPrefix(buf, s, e, "tap")
            || bytesHasPrefix(buf, s, e, "tailscale")
            || bytesHasPrefix(buf, s, e, "ppp")
    }

    private static func parseDFLine(
        _ rawLine: String,
        isMacOS: Bool
    ) -> (filesystem: String, mountPoint: String, totalBytes: UInt64, usedBytes: UInt64)? {
        var line = rawLine
        let parsed: (filesystem: String, mountPoint: String, totalBytes: UInt64, usedBytes: UInt64)? = line.withUTF8 { buf in
            guard let base = buf.baseAddress else { return nil }
            let ptr = UnsafeBufferPointer(start: base, count: buf.count)
            var s = 0
            var e = buf.count
            trimASCIIBytes(ptr, &s, &e)
            guard s < e else { return nil }
            return parseDFBytes(ptr, s, e, isMacOS: isMacOS)
        }
        return parsed
    }

    private static func finalizeDiskPartitions(
        _ rows: [(filesystem: String, mountPoint: String, totalBytes: UInt64, usedBytes: UInt64)],
        defaultFilesystem: String,
        isSSD: Bool,
        diskType: String
    ) -> (
        partitions: [DiskPartitionItem],
        primary: (filesystem: String, mountPoint: String, totalBytes: UInt64, usedBytes: UInt64)
    ) {
        var seenMounts = Set<String>()
        seenMounts.reserveCapacity(rows.count)
        var deduped: [(filesystem: String, mountPoint: String, totalBytes: UInt64, usedBytes: UInt64)] = []
        deduped.reserveCapacity(rows.count)
        for row in rows {
            if seenMounts.insert(row.mountPoint).inserted {
                deduped.append(row)
            }
        }
        guard !deduped.isEmpty else {
            return ([], (defaultFilesystem, "/", 0, 0))
        }
        let primary = deduped.first(where: { $0.mountPoint == "/" })
            ?? deduped.first(where: { $0.mountPoint == "/System/Volumes/Data" })
            ?? deduped[0]
        let items = deduped.map { row in
            DiskPartitionItem(
                filesystem: row.filesystem,
                mountPoint: row.mountPoint,
                totalBytes: row.totalBytes,
                usedBytes: row.usedBytes,
                isSSD: isSSD,
                diskType: diskType
            )
        }
        return (items, primary)
    }

    private func parseSwapKeyword(_ text: String, keyword: String) -> UInt64 {
        guard let range = text.range(of: keyword) else { return 0 }
        let after = text[range.upperBound...].trimmingCharacters(in: .whitespaces)
        var numStr = ""
        var unit = "M"
        for char in after {
            if char.isNumber || char == "." {
                numStr.append(char)
            } else if char == "G" || char == "g" {
                unit = "G"
                break
            } else if char == "M" || char == "m" {
                unit = "M"
                break
            } else if char == "K" || char == "k" {
                unit = "K"
                break
            } else if !numStr.isEmpty {
                break
            }
        }
        guard let val = Double(numStr) else { return 0 }
        switch unit {
        case "G": return UInt64(val * 1024 * 1024 * 1024)
        case "M": return UInt64(val * 1024 * 1024)
        case "K": return UInt64(val * 1024)
        default: return UInt64(val)
        }
    }
}
