import Foundation
import os

/// Lightweight Unified Logging (`os.Logger`) facade for AetherTerm.
/// Callers MUST pass sanitized descriptions only — never log passwords, passphrases,
/// private keys, auth tokens, or raw private hostnames/IPs.
public enum ApexLog {
    public static let subsystem = "com.apexterm.app"

    public static let ssh = Logger(subsystem: subsystem, category: "ssh")
    public static let sftp = Logger(subsystem: subsystem, category: "sftp")
    public static let sync = Logger(subsystem: subsystem, category: "sync")
    public static let keychain = Logger(subsystem: subsystem, category: "keychain")
    public static let ui = Logger(subsystem: subsystem, category: "ui")
    public static let update = Logger(subsystem: subsystem, category: "update")

    private static let ipv4Regex = try? NSRegularExpression(
        pattern: #"\b(?:\d{1,3}\.){3}\d{1,3}\b"#,
        options: []
    )
    private static let ipv6Regex = try? NSRegularExpression(
        pattern: #"(?:[0-9a-fA-F]{1,4}:){2,7}[0-9a-fA-F]{0,4}"#,
        options: []
    )
    private static let userAtHostRegex = try? NSRegularExpression(
        pattern: #"\b[A-Za-z0-9._-]+@[A-Za-z0-9._:-]+\b"#,
        options: []
    )
    private static let secretKVRegex = try? NSRegularExpression(
        pattern: #"(?i)\b(password|passwd|passphrase|secret|token|authorization)\s*[:=]\s*\S+"#,
        options: []
    )

    /// Redacts IP literals, `user@host` tokens, and common credential assignments before writing to Unified Logs.
    public static func sanitize(_ raw: String) -> String {
        var result = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        if result.contains("PRIVATE KEY") {
            return "[REDACTED PRIVATE KEY CONTENT]"
        }
        let replacements: [(NSRegularExpression?, String)] = [
            (secretKVRegex, "$1=<redacted>"),
            (userAtHostRegex, "<redacted-endpoint>"),
            (ipv4Regex, "<redacted-ip>"),
            (ipv6Regex, "<redacted-ipv6>")
        ]
        for (regex, template) in replacements {
            guard let regex else { continue }
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: template)
        }
        if result.count > 512 {
            result = String(result.prefix(512)) + "…"
        }
        return result
    }
}
