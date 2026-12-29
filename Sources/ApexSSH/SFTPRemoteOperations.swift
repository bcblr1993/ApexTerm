import Foundation

/// Supported remote archive formats for SFTP compression.
public enum SFTPArchiveFormat: String, Sendable, CaseIterable {
    case tarGz = "tar.gz"
    case zip = "zip"

    public var fileExtension: String { ".\(rawValue)" }

    public var menuTitle: String {
        switch self {
        case .tarGz: return "压缩为 .tar.gz"
        case .zip: return "压缩为 .zip"
        }
    }
}

/// Remote SFTP search mode.
public enum SFTPSearchMode: String, Sendable, CaseIterable, Identifiable {
    case filename = "文件名"
    case content = "文件内容"

    public var id: String { rawValue }
}

/// Represents a remote file or content search match returned by `SFTPRemoteOperations`.
public struct SFTPSearchHit: Identifiable, Sendable, Equatable, Hashable {
    public var id: String { "\(path)#\(lineNumber ?? -1)#\(snippet ?? "")" }
    public let path: String
    public let lineNumber: Int?
    public let snippet: String?

    public init(path: String, lineNumber: Int? = nil, snippet: String? = nil) {
        self.path = path
        self.lineNumber = lineNumber
        self.snippet = snippet
    }

    public var fileName: String {
        (path as NSString).lastPathComponent
    }

    public var parentDirectory: String {
        let dir = (path as NSString).deletingLastPathComponent
        return dir.isEmpty ? "/" : dir
    }
}

/// Pure command builders and parsers for remote SFTP archive, extract, and search operations.
public enum SFTPRemoteOperations: Sendable {
    public static func posixSingleQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    public static func shellQuotedRemotePath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "~" {
            return "\"$HOME\""
        }
        if trimmed.hasPrefix("~/") {
            let suffix = String(trimmed.dropFirst(2))
            return suffix.isEmpty ? "\"$HOME\"" : "\"$HOME\"/\(posixSingleQuoted(suffix))"
        }
        return posixSingleQuoted(trimmed)
    }

    public static func isSupportedArchiveName(_ name: String) -> Bool {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.hasSuffix(".tar.gz")
            || lower.hasSuffix(".tgz")
            || lower.hasSuffix(".tar")
            || lower.hasSuffix(".zip")
    }

    public static func isSafeRelativeName(_ name: String) -> Bool {
        !name.isEmpty
            && name != "."
            && name != ".."
            && !name.contains("/")
            && !name.contains("\0")
    }

    public static func isValidOctalPermissions(_ mode: String) -> Bool {
        let trimmed = mode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 3 || trimmed.count == 4 else { return false }
        return trimmed.unicodeScalars.allSatisfy { $0 >= "0" && $0 <= "7" }
    }

    public static func removeDirectoryCommand(remotePath: String) -> String? {
        let trimmed = remotePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !containsPathTraversal(trimmed) else {
            return nil
        }
        // Collapse repeated slashes and strip trailing slashes / "/." segments to block "~/", "//", "/.", "./", "~//" etc.
        var normalized = trimmed
        while normalized.contains("//") {
            normalized = normalized.replacingOccurrences(of: "//", with: "/")
        }
        while normalized.count > 1 && normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        while normalized.hasSuffix("/.") {
            normalized = String(normalized.dropLast(2))
            if normalized.isEmpty { normalized = "/" }
        }
        let forbidden: Set<String> = ["", "/", "~", ".", "..", "$HOME", "${HOME}"]
        guard !forbidden.contains(normalized) else {
            return nil
        }
        return "rm -rf -- \(shellQuotedRemotePath(trimmed))"
    }

    public static func chmodRecursiveCommand(remotePath: String, permissions: String) -> String? {
        let path = remotePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let mode = permissions.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty,
              !containsPathTraversal(path),
              isValidOctalPermissions(mode) else {
            return nil
        }
        return "chmod -R -- \(posixSingleQuoted(mode)) \(shellQuotedRemotePath(path))"
    }

    /// Builds a shell-safe `cp -a --` command to duplicate a remote file or directory.
    public static func duplicateCommand(sourcePath: String, destinationPath: String) -> String? {
        let src = sourcePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let dst = destinationPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !src.isEmpty,
              !dst.isEmpty,
              src != dst,
              src != "/",
              dst != "/",
              !src.contains("\r"), !src.contains("\n"),
              !dst.contains("\r"), !dst.contains("\n"),
              !containsPathTraversal(src),
              !containsPathTraversal(dst) else {
            return nil
        }
        return "cp -a -- \(shellQuotedRemotePath(src)) \(shellQuotedRemotePath(dst))"
    }

    /// Builds a shell-safe `ln -s --` command to create a symbolic link at `linkPath` pointing to `targetPath`.
    public static func createSymlinkCommand(targetPath: String, linkPath: String) -> String? {
        let target = targetPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let link = linkPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty,
              !link.isEmpty,
              target != link,
              link != "/",
              link != "~",
              !target.contains("\0"), !target.contains("\r"), !target.contains("\n"),
              !link.contains("\r"), !link.contains("\n"),
              !containsPathTraversal(link) else {
            return nil
        }
        return "ln -s -- \(shellQuotedRemotePath(target)) \(shellQuotedRemotePath(link))"
    }

    public static func formatCommandFailure(_ result: SSHCommandResult, fallback: String? = nil) -> String? {
        guard result.exitCode != 0 else { return nil }
        let detail = [result.stderr, result.stdout]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        return detail ?? fallback ?? "命令执行失败 (退出码 \(result.exitCode))"
    }

    public static func availableRemoteName(
        for desiredName: String,
        isDirectory: Bool,
        existingNames: Set<String>
    ) -> String {
        guard existingNames.contains(desiredName) else { return desiredName }
        let (stem, ext) = splitStemAndExtension(desiredName, isDirectory: isDirectory)
        var index = 2
        while true {
            let candidate = ext.isEmpty ? "\(stem) (\(index))" : "\(stem) (\(index)).\(ext)"
            if !existingNames.contains(candidate) {
                return candidate
            }
            index += 1
        }
    }

    private static func splitStemAndExtension(_ name: String, isDirectory: Bool) -> (String, String) {
        guard !isDirectory, !name.hasPrefix(".") else {
            return (name, "")
        }
        let compoundSuffixes = ["tar.gz", "tar.bz2", "tar.xz", "tar.zst"]
        let lower = name.lowercased()
        for compound in compoundSuffixes {
            if lower.hasSuffix("." + compound), name.count > compound.count + 1 {
                let cutIndex = name.index(name.endIndex, offsetBy: -(compound.count + 1))
                return (String(name[..<cutIndex]), compound)
            }
        }
        if let dot = name.lastIndex(of: "."), dot > name.startIndex {
            return (String(name[..<dot]), String(name[name.index(after: dot)...]))
        }
        return (name, "")
    }

    public enum SFTPSymlinkTargetKind: Sendable, Equatable {
        case regularFile
        case directory
        case broken
        case unknown
    }

    public static func symlinkProbeCommand(remotePath: String) -> String? {
        let trimmed = remotePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !containsPathTraversal(trimmed) else { return nil }
        let quoted = shellQuotedRemotePath(trimmed)
        return "if [ -d \(quoted) ]; then echo '__AETHER_SYMLINK_DIR__'; elif [ -f \(quoted) ]; then echo '__AETHER_SYMLINK_FILE__'; elif [ -L \(quoted) ]; then echo '__AETHER_SYMLINK_BROKEN__'; else echo '__AETHER_SYMLINK_UNKNOWN__'; fi"
    }

    public static func parseSymlinkProbeOutput(_ raw: String) -> SFTPSymlinkTargetKind {
        if raw.contains("__AETHER_SYMLINK_DIR__") { return .directory }
        if raw.contains("__AETHER_SYMLINK_FILE__") { return .regularFile }
        if raw.contains("__AETHER_SYMLINK_BROKEN__") { return .broken }
        return .unknown
    }

    private static func containsPathTraversal(_ path: String) -> Bool {
        path.contains("\0") || path.split(separator: "/").contains("..")
    }

    /// Builds a shell-safe remote command to compress `items` inside `inDirectory`.
    public static func archiveCommand(
        items: [String],
        inDirectory: String,
        format: SFTPArchiveFormat,
        archiveName: String
    ) -> String? {
        let dir = inDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetArchive = archiveName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !dir.isEmpty,
              !containsPathTraversal(dir),
              isSafeRelativeName(targetArchive),
              !items.isEmpty else {
            return nil
        }
        let cleanItems = items.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard cleanItems.allSatisfy(isSafeRelativeName) else { return nil }

        let safeDir = shellQuotedRemotePath(dir)
        let cdPrefix = dir.hasPrefix("-") ? "cd -- " : "cd "
        let archiveNeedsPrefix = targetArchive.hasPrefix("-") || targetArchive.contains(":")
        let safeArchive = posixSingleQuoted(archiveNeedsPrefix ? "./\(targetArchive)" : targetArchive)
        let safeOperands = cleanItems.map { item -> String in
            let safeName = item.hasPrefix("-") ? "./\(item)" : item
            return posixSingleQuoted(safeName)
        }.joined(separator: " ")

        switch format {
        case .tarGz:
            return "\(cdPrefix)\(safeDir) && tar -czf \(safeArchive) \(safeOperands) 2>&1"
        case .zip:
            return "\(cdPrefix)\(safeDir) && if command -v zip >/dev/null 2>&1; then zip -rq \(safeArchive) \(safeOperands) 2>&1; else echo 'zip command not found on remote host' >&2; exit 127; fi"
        }
    }

    /// Builds a shell-safe remote command to extract `.tar.gz`, `.tgz`, `.tar`, or `.zip` into `targetDirectory`.
    public static func extractCommand(archivePath: String, targetDirectory: String) -> String? {
        let archive = archivePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = targetDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !archive.isEmpty,
              !target.isEmpty,
              !containsPathTraversal(archive),
              !containsPathTraversal(target) else {
            return nil
        }

        let normalizedArchive = (archive.hasPrefix("-") || (!archive.hasPrefix("/") && !archive.hasPrefix("~") && archive.contains(":")))
            ? "./\(archive)"
            : archive
        let normalizedTarget = target.hasPrefix("-") ? "./\(target)" : target
        let safeArchive = shellQuotedRemotePath(normalizedArchive)
        let safeTarget = shellQuotedRemotePath(normalizedTarget)
        let lower = archive.lowercased()

        if lower.hasSuffix(".tar.gz") || lower.hasSuffix(".tgz") {
            return "mkdir -p \(safeTarget) && tar -xzf \(safeArchive) -C \(safeTarget) 2>&1"
        } else if lower.hasSuffix(".tar") {
            return "mkdir -p \(safeTarget) && tar -xf \(safeArchive) -C \(safeTarget) 2>&1"
        } else if lower.hasSuffix(".zip") {
            return "mkdir -p \(safeTarget) && if command -v unzip >/dev/null 2>&1; then unzip -oq \(safeArchive) -d \(safeTarget) 2>&1; else echo 'unzip command not found on remote host' >&2; exit 127; fi"
        }
        return nil
    }

    /// Builds a bounded remote `find` or `grep -F` search command.
    public static func searchCommand(
        basePath: String,
        query: String,
        mode: SFTPSearchMode,
        maxDepth: Int = 5,
        maxResults: Int = 200
    ) -> String? {
        let base = basePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty, !q.isEmpty, !containsPathTraversal(base), !q.contains("\0") else {
            return nil
        }
        let depth = min(max(1, maxDepth), 10)
        let limit = min(max(1, maxResults), 500)
        let normalizedBase = base.hasPrefix("-") ? "./\(base)" : base
        let safeBase = shellQuotedRemotePath(normalizedBase)

        switch mode {
        case .filename:
            // Escape glob metacharacters so user input is treated as substring match.
            var escapedGlob = ""
            for ch in q {
                if ch == "*" || ch == "?" || ch == "[" || ch == "]" || ch == "\\" {
                    escapedGlob.append("\\")
                }
                escapedGlob.append(ch)
            }
            let patternArg = posixSingleQuoted("*\(escapedGlob)*")
            return "find \(safeBase) -maxdepth \(depth) -iname \(patternArg) 2>/dev/null | head -n \(limit)"
        case .content:
            let queryArg = posixSingleQuoted(q)
            return "grep -rnI --max-count=5 -F -- \(queryArg) \(safeBase) 2>/dev/null | head -n \(limit)"
        }
    }

    /// Parses stdout from `searchCommand` into structured `SFTPSearchHit` entries.
    public static func parseSearchOutput(_ raw: String, mode: SFTPSearchMode) -> [SFTPSearchHit] {
        var hits: [SFTPSearchHit] = []
        for rawLine in raw.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            guard !line.isEmpty else { continue }

            switch mode {
            case .filename:
                hits.append(SFTPSearchHit(path: line, lineNumber: nil, snippet: nil))
            case .content:
                // Format: <path>:<lineNumber>:<matched content> (paths may themselves contain `:`)
                guard let hit = parseContentSearchLine(line) else { continue }
                hits.append(hit)
            }
        }
        return hits
    }

    private static func parseContentSearchLine(_ line: String) -> SFTPSearchHit? {
        var searchStart = line.startIndex
        while searchStart < line.endIndex,
              let firstColon = line[searchStart...].firstIndex(of: ":") {
            let afterFirst = line.index(after: firstColon)
            guard afterFirst < line.endIndex else { return nil }
            if let secondColon = line[afterFirst...].firstIndex(of: ":") {
                let lineStr = String(line[afterFirst..<secondColon])
                if !lineStr.isEmpty, lineStr.allSatisfy(\.isNumber), let lineNum = Int(lineStr) {
                    let path = String(line[..<firstColon])
                    guard !path.isEmpty else { return nil }
                    let snippet = String(line[line.index(after: secondColon)...])
                        .trimmingCharacters(in: .whitespaces)
                    return SFTPSearchHit(path: path, lineNumber: lineNum, snippet: snippet)
                }
            }
            searchStart = afterFirst
        }
        return nil
    }
}
