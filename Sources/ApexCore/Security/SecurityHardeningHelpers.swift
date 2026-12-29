import Foundation
import Darwin

/// Shared low-level security hardening primitives for quarantine tagging, secure file wiping,
/// private file permissions (`0700`/`0600`), and HTTPS redirect downgrade prevention.
public enum SecurityHardeningHelpers {
    /// Applies macOS `com.apple.quarantine` extended attribute so files downloaded from untrusted
    /// remote hosts (e.g. ZMODEM or SFTP external edit) go through Gatekeeper checks if opened.
    @discardableResult
    public static func applyQuarantine(to url: URL, agentName: String = "AetherTerm") -> Bool {
        let epochHex = String(Int(Date().timeIntervalSince1970), radix: 16)
        // 0083 = kLSQuarantineFlagDownloaded | kLSQuarantineFlagUserApproved(unset) | standard download flag
        let value = "0083;\(epochHex);\(agentName);"
        let bytes = Array(value.utf8)
        let rc = bytes.withUnsafeBufferPointer { buf in
            setxattr(url.path, "com.apple.quarantine", buf.baseAddress, buf.count, 0, XATTR_NOFOLLOW)
        }
        return rc == 0
    }

    /// Overwrites a regular file's bytes with zeros before unlinking it (best-effort hygiene for temp secrets).
    public static func zeroAndRemoveFile(at url: URL) {
        var st = stat()
        if lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size > 0, st.st_size <= 16_777_216 {
            let fd = open(url.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
            if fd >= 0 {
                let total = Int(st.st_size)
                let zeros = [UInt8](repeating: 0, count: min(total, 65_536))
                var remaining = total
                while remaining > 0 {
                    let count = min(remaining, zeros.count)
                    let written = zeros.withUnsafeBytes { raw in
                        Darwin.write(fd, raw.baseAddress, count)
                    }
                    if written <= 0 { break }
                    remaining -= written
                }
                _ = fsync(fd)
                Darwin.close(fd)
            }
        }
        try? FileManager.default.removeItem(at: url)
    }

    /// Creates a directory (if needed) and enforces `0700` POSIX permissions.
    public static func ensurePrivateDirectory(at directory: URL) throws {
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        _ = chmod(directory.path, 0o700)
    }

    /// Atomically writes `data` to `fileURL` and enforces `0600` POSIX permissions on the resulting file.
    public static func writePrivateFileAtomically(_ data: Data, to fileURL: URL) throws {
        try ensurePrivateDirectory(at: fileURL.deletingLastPathComponent())
        let tempURL = fileURL.deletingLastPathComponent()
            .appendingPathComponent(".\(fileURL.lastPathComponent).tmp-\(UUID().uuidString)")
        let fd = open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            // Fallback to Foundation atomic write + chmod if POSIX open fails unexpectedly
            try data.write(to: fileURL, options: .atomic)
            _ = chmod(fileURL.path, 0o600)
            return
        }
        var createdTemp = true
        defer {
            if createdTemp {
                try? FileManager.default.removeItem(at: tempURL)
            }
        }
        do {
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try handle.write(contentsOf: data)
            try handle.close()
            guard rename(tempURL.path, fileURL.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            createdTemp = false
            _ = chmod(fileURL.path, 0o600)
        } catch {
            throw error
        }
    }

    /// Returns true if an HTTP redirect from `originalURL` to `redirectURL` downgrades HTTPS to non-HTTPS.
    public static func isHTTPSDowngradeRedirect(from originalURL: URL?, to redirectURL: URL?) -> Bool {
        guard originalURL?.scheme?.lowercased() == "https" else { return false }
        return redirectURL?.scheme?.lowercased() != "https"
    }
}

/// `URLSessionTaskDelegate` that rejects any HTTP redirect attempting to downgrade `https://` to `http://`
/// (or another non-HTTPS scheme) and refuses to forward `Authorization` headers across different hosts.
public final class HTTPSOnlyRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    public static let shared = HTTPSOnlyRedirectDelegate()

    public override init() {
        super.init()
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        if SecurityHardeningHelpers.isHTTPSDowngradeRedirect(
            from: task.originalRequest?.url ?? task.currentRequest?.url,
            to: request.url
        ) {
            completionHandler(nil)
            return
        }
        var sanitized = request
        if let origHost = (task.originalRequest?.url ?? task.currentRequest?.url)?.host?.lowercased(),
           let newHost = request.url?.host?.lowercased(),
           origHost != newHost {
            sanitized.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        completionHandler(sanitized)
    }
}
