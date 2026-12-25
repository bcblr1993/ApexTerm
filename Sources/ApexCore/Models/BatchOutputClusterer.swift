import Foundation

/// Options controlling how batch `stdout` payloads are normalized prior to clustering and diffing.
public struct BatchOutputNormalizationOptions: OptionSet, Sendable, Hashable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    /// Normalize `\r\n` / `\r` line endings, trim trailing horizontal spaces per line, and trim outer blank lines.
    public static let whitespaceAndLineEndings = BatchOutputNormalizationOptions(rawValue: 1 << 0)
    /// Mask each host's own hostname / address tokens with `<HOST>`.
    public static let ignoreHostnames = BatchOutputNormalizationOptions(rawValue: 1 << 1)
    /// Mask ISO-8601, syslog, HH:MM:SS, and Unix epoch timestamps with `<TIMESTAMP>`.
    public static let ignoreTimestamps = BatchOutputNormalizationOptions(rawValue: 1 << 2)
    /// Mask standard RFC 4122 UUID strings with `<UUID>`.
    public static let ignoreUUIDs = BatchOutputNormalizationOptions(rawValue: 1 << 3)
    /// Mask remaining standalone numeric literals with `<NUM>`.
    public static let ignoreNumbers = BatchOutputNormalizationOptions(rawValue: 1 << 4)

    public static let `default`: BatchOutputNormalizationOptions = [
        .whitespaceAndLineEndings,
        .ignoreHostnames,
        .ignoreTimestamps,
        .ignoreUUIDs
    ]

    public static let strict: BatchOutputNormalizationOptions = [
        .whitespaceAndLineEndings
    ]
}

/// Host execution sample fed into `BatchOutputClusterer`.
public struct BatchOutputHostSample: Identifiable, Sendable, Equatable, Hashable {
    public let id: UUID
    public let hostName: String
    public let hostAddress: String
    public let stdout: String
    public let stderr: String
    public let exitCode: Int32?
    public let isSucceeded: Bool

    public init(
        id: UUID,
        hostName: String,
        hostAddress: String,
        stdout: String,
        stderr: String = "",
        exitCode: Int32? = 0,
        isSucceeded: Bool = true
    ) {
        self.id = id
        self.hostName = hostName
        self.hostAddress = hostAddress
        self.stdout = stdout
        self.stderr = stderr
        self.exitCode = exitCode
        self.isSucceeded = isSucceeded
    }
}

/// Line classification inside a cluster diff relative to the baseline output.
public enum BatchOutputDiffKind: String, Sendable, Equatable, Hashable {
    case unchanged
    case removed
    case added
}

/// A single line in the line-level diff between the baseline cluster and a drift cluster.
public struct BatchOutputDiffLine: Identifiable, Sendable, Equatable, Hashable {
    public let id: Int
    public let kind: BatchOutputDiffKind
    public let text: String
    public let baselineLineNumber: Int?
    public let targetLineNumber: Int?

    public init(
        id: Int,
        kind: BatchOutputDiffKind,
        text: String,
        baselineLineNumber: Int? = nil,
        targetLineNumber: Int? = nil
    ) {
        self.id = id
        self.kind = kind
        self.text = text
        self.baselineLineNumber = baselineLineNumber
        self.targetLineNumber = targetLineNumber
    }
}

/// A group of hosts whose normalized `stdout` matches identically.
public struct BatchOutputCluster: Identifiable, Sendable, Equatable {
    public let id: String
    public let isBaseline: Bool
    public let normalizedOutput: String
    public let representativeHost: BatchOutputHostSample
    public let hosts: [BatchOutputHostSample]
    public let diffFromBaseline: [BatchOutputDiffLine]

    public var hostCount: Int { hosts.count }
    public var addedLineCount: Int { diffFromBaseline.filter { $0.kind == .added }.count }
    public var removedLineCount: Int { diffFromBaseline.filter { $0.kind == .removed }.count }
    public var unchangedLineCount: Int { diffFromBaseline.filter { $0.kind == .unchanged }.count }
    public var hasDiffChanges: Bool { addedLineCount > 0 || removedLineCount > 0 }
}

/// Complete clustering and baseline-diff summary across a batch run.
public struct BatchOutputClusteringReport: Sendable, Equatable {
    public let totalHostCount: Int
    public let clusters: [BatchOutputCluster]
    public let options: BatchOutputNormalizationOptions

    public var baselineCluster: BatchOutputCluster? {
        clusters.first(where: \.isBaseline) ?? clusters.first
    }

    public var driftClusters: [BatchOutputCluster] {
        clusters.filter { !$0.isBaseline }
    }

    public var baselineHostCount: Int {
        baselineCluster?.hostCount ?? 0
    }

    public var driftHostCount: Int {
        max(0, totalHostCount - baselineHostCount)
    }

    public var consistencyRate: Double {
        guard totalHostCount > 0 else { return 0 }
        return Double(baselineHostCount) / Double(totalHostCount)
    }

    public var consistencyPercentText: String {
        guard totalHostCount > 0 else { return "0%" }
        let pct = consistencyRate * 100.0
        if abs(pct.rounded() - pct) < 0.05 {
            return String(format: "%.0f%%", pct.rounded())
        }
        return String(format: "%.1f%%", pct)
    }

    public var summaryText: String {
        guard totalHostCount > 0 else { return "暂无主机输出" }
        if driftHostCount == 0 {
            return "\(baselineHostCount) 台全部一致 (\(consistencyPercentText))"
        }
        return "\(baselineHostCount) 台基准一致 · \(driftHostCount) 台漂移 (一致率 \(consistencyPercentText))"
    }
}

/// Automatically clusters multi-host batch `stdout` outputs into a majority baseline cluster
/// and drift clusters, computing normalized line-level diffs against the baseline.
public enum BatchOutputClusterer {

    private static let uuidRegex = try? NSRegularExpression(
        pattern: #"\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b"#
    )
    private static let isoTimestampRegex = try? NSRegularExpression(
        pattern: #"\b\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:?\d{2})?\b"#
    )
    private static let dateTimeRegex = try? NSRegularExpression(
        pattern: #"\b\d{4}[/-]\d{2}[/-]\d{2}(?:[ T]\d{2}:\d{2}(?::\d{2})?)?\b"#
    )
    private static let syslogTimestampRegex = try? NSRegularExpression(
        pattern: #"\b(?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)\s+\d{1,2}\s+\d{2}:\d{2}:\d{2}\b"#
    )
    private static let timeOfDayRegex = try? NSRegularExpression(
        pattern: #"\b\d{2}:\d{2}:\d{2}(?:[.,]\d{1,6})?\b"#
    )
    private static let epochTimestampRegex = try? NSRegularExpression(
        pattern: #"\b1[4-9]\d{8}(?:\d{3})?\b"#
    )
    private static let standaloneNumberRegex = try? NSRegularExpression(
        pattern: #"\b\d+(?:\.\d+)?\b"#
    )

    /// Clusters `samples` by normalized `stdout`, identifies the largest cluster as baseline,
    /// and computes line-level diffs for every drift cluster.
    public static func cluster(
        samples: [BatchOutputHostSample],
        options: BatchOutputNormalizationOptions = .default
    ) -> BatchOutputClusteringReport {
        guard !samples.isEmpty else {
            return BatchOutputClusteringReport(totalHostCount: 0, clusters: [], options: options)
        }

        struct Bucket {
            let normalizedOutput: String
            var hosts: [BatchOutputHostSample]
            let firstIndex: Int
        }

        var bucketIndexByKey: [String: Int] = [:]
        var buckets: [Bucket] = []

        for (idx, sample) in samples.enumerated() {
            let normalized = normalize(
                sample.stdout,
                hostName: sample.hostName,
                hostAddress: sample.hostAddress,
                options: options
            )
            if let existingIdx = bucketIndexByKey[normalized] {
                buckets[existingIdx].hosts.append(sample)
            } else {
                bucketIndexByKey[normalized] = buckets.count
                buckets.append(Bucket(normalizedOutput: normalized, hosts: [sample], firstIndex: idx))
            }
        }

        // Baseline = largest cluster; tie-break by succeeded host count, then earliest appearance.
        let sortedBuckets = buckets.sorted { lhs, rhs in
            if lhs.hosts.count != rhs.hosts.count {
                return lhs.hosts.count > rhs.hosts.count
            }
            let lhsSuccess = lhs.hosts.filter(\.isSucceeded).count
            let rhsSuccess = rhs.hosts.filter(\.isSucceeded).count
            if lhsSuccess != rhsSuccess {
                return lhsSuccess > rhsSuccess
            }
            return lhs.firstIndex < rhs.firstIndex
        }

        guard let baselineBucket = sortedBuckets.first else {
            return BatchOutputClusteringReport(totalHostCount: 0, clusters: [], options: options)
        }

        let baselineText = baselineBucket.normalizedOutput
        let clusters: [BatchOutputCluster] = sortedBuckets.enumerated().map { clusterIdx, bucket in
            let isBaseline = (clusterIdx == 0)
            let rep = bucket.hosts.first(where: \.isSucceeded) ?? bucket.hosts[0]
            let diff = isBaseline ? [] : diffLines(baseline: baselineText, target: bucket.normalizedOutput)
            return BatchOutputCluster(
                id: isBaseline ? "baseline" : "drift-\(clusterIdx)",
                isBaseline: isBaseline,
                normalizedOutput: bucket.normalizedOutput,
                representativeHost: rep,
                hosts: bucket.hosts,
                diffFromBaseline: diff
            )
        }

        return BatchOutputClusteringReport(
            totalHostCount: samples.count,
            clusters: clusters,
            options: options
        )
    }

    /// Normalizes a single host's `stdout` according to `options`.
    public static func normalize(
        _ rawOutput: String,
        hostName: String = "",
        hostAddress: String = "",
        options: BatchOutputNormalizationOptions = .default
    ) -> String {
        var text = rawOutput
        if options.contains(.whitespaceAndLineEndings) {
            text = text
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")

            var lines = text.components(separatedBy: "\n").map { line in
                var end = line.endIndex
                while end > line.startIndex {
                    let prev = line.index(before: end)
                    if line[prev] == " " || line[prev] == "\t" {
                        end = prev
                    } else {
                        break
                    }
                }
                return String(line[..<end])
            }
            while let first = lines.first, first.trimmingCharacters(in: .whitespaces).isEmpty {
                lines.removeFirst()
            }
            while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
                lines.removeLast()
            }
            text = lines.joined(separator: "\n")
        }

        if options.contains(.ignoreHostnames) {
            for token in extractHostTokens(hostName: hostName, hostAddress: hostAddress) {
                let escaped = NSRegularExpression.escapedPattern(for: token)
                let pattern = "(?i)(?<![A-Za-z0-9_.-])\(escaped)(?![A-Za-z0-9_.-])"
                if let regex = try? NSRegularExpression(pattern: pattern) {
                    let range = NSRange(text.startIndex..<text.endIndex, in: text)
                    text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: "<HOST>")
                }
            }
        }

        if options.contains(.ignoreUUIDs) {
            text = replaceMatches(in: text, regex: uuidRegex, template: "<UUID>")
        }

        if options.contains(.ignoreTimestamps) {
            text = replaceMatches(in: text, regex: isoTimestampRegex, template: "<TIMESTAMP>")
            text = replaceMatches(in: text, regex: dateTimeRegex, template: "<TIMESTAMP>")
            text = replaceMatches(in: text, regex: syslogTimestampRegex, template: "<TIMESTAMP>")
            text = replaceMatches(in: text, regex: timeOfDayRegex, template: "<TIMESTAMP>")
            text = replaceMatches(in: text, regex: epochTimestampRegex, template: "<TIMESTAMP>")
        }

        if options.contains(.ignoreNumbers) {
            text = replaceMatches(in: text, regex: standaloneNumberRegex, template: "<NUM>")
        }

        return text
    }

    /// Computes line-level diff entries comparing `target` against `baseline`.
    public static func diffLines(baseline: String, target: String) -> [BatchOutputDiffLine] {
        if baseline == target {
            let lines = splitLinesForDiff(baseline)
            return lines.enumerated().map { idx, text in
                BatchOutputDiffLine(
                    id: idx,
                    kind: .unchanged,
                    text: text,
                    baselineLineNumber: idx + 1,
                    targetLineNumber: idx + 1
                )
            }
        }
        let baseLines = splitLinesForDiff(baseline)
        let targetLines = splitLinesForDiff(target)
        let difference = targetLines.difference(from: baseLines)

        var removedOffsets = Set<Int>()
        for change in difference.removals {
            if case .remove(let offset, _, _) = change {
                removedOffsets.insert(offset)
            }
        }

        var insertedOffsets = Set<Int>()
        for change in difference.insertions {
            if case .insert(let offset, _, _) = change {
                insertedOffsets.insert(offset)
            }
        }

        var result: [BatchOutputDiffLine] = []
        result.reserveCapacity(baseLines.count + insertedOffsets.count)

        var bIdx = 0
        var tIdx = 0
        var lineID = 0

        while bIdx < baseLines.count || tIdx < targetLines.count {
            if bIdx < baseLines.count && removedOffsets.contains(bIdx) {
                result.append(
                    BatchOutputDiffLine(
                        id: lineID,
                        kind: .removed,
                        text: baseLines[bIdx],
                        baselineLineNumber: bIdx + 1,
                        targetLineNumber: nil
                    )
                )
                lineID += 1
                bIdx += 1
            } else if tIdx < targetLines.count && insertedOffsets.contains(tIdx) {
                result.append(
                    BatchOutputDiffLine(
                        id: lineID,
                        kind: .added,
                        text: targetLines[tIdx],
                        baselineLineNumber: nil,
                        targetLineNumber: tIdx + 1
                    )
                )
                lineID += 1
                tIdx += 1
            } else if bIdx < baseLines.count && tIdx < targetLines.count {
                result.append(
                    BatchOutputDiffLine(
                        id: lineID,
                        kind: .unchanged,
                        text: baseLines[bIdx],
                        baselineLineNumber: bIdx + 1,
                        targetLineNumber: tIdx + 1
                    )
                )
                lineID += 1
                bIdx += 1
                tIdx += 1
            } else {
                break
            }
        }

        return result
    }

    // MARK: - Private Helpers

    private static func splitLinesForDiff(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        return text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
    }

    private static func replaceMatches(
        in text: String,
        regex: NSRegularExpression?,
        template: String
    ) -> String {
        guard let regex else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }

    private static func extractHostTokens(hostName: String, hostAddress: String) -> [String] {
        var rawCandidates: [String] = []

        let trimmedName = hostName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedName.isEmpty {
            rawCandidates.append(trimmedName)
        }

        var addr = hostAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        if let atIdx = addr.lastIndex(of: "@") {
            addr = String(addr[addr.index(after: atIdx)...])
        }
        if addr.hasPrefix("[") {
            if let closeIdx = addr.firstIndex(of: "]") {
                let inner = String(addr[addr.index(after: addr.startIndex)..<closeIdx])
                if !inner.isEmpty {
                    rawCandidates.append(inner)
                }
            }
        } else if let colonIdx = addr.lastIndex(of: ":"), addr.firstIndex(of: ":") == colonIdx {
            let hostPart = String(addr[..<colonIdx])
            if !hostPart.isEmpty {
                rawCandidates.append(hostPart)
            }
        } else if !addr.isEmpty {
            rawCandidates.append(addr)
        }

        var expanded: Set<String> = []
        for candidate in rawCandidates {
            let clean = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard clean.count >= 2 else { continue }
            expanded.insert(clean)
            // Also include short hostname prefix if candidate looks like an FQDN (contains letters, not a pure IP)
            if let dotIdx = clean.firstIndex(of: ".") {
                let short = String(clean[..<dotIdx])
                let hasLetters = short.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) })
                if hasLetters && short.count >= 2 {
                    expanded.insert(short)
                }
            }
        }

        return expanded.sorted { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            return lhs < rhs
        }
    }
}
