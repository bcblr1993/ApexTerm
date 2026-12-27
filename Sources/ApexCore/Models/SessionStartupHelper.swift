import Foundation

/// Supported interactive shell types for zero-disk remote shell integration injection.
public enum RemoteShellKind: String, Sendable, Equatable, CaseIterable {
    case bash
    case zsh
    case fish
    case unsupported
}

/// Validation, shell-quoting, and iCloud sanitization utilities for session login startup scripts,
/// initial working directories, and environment variables.
public enum SessionStartupHelper: Sendable {

    /// Restricted dynamic linker / shell execution environment variables that must never be overridden.
    private static let restrictedKeys: Set<String> = [
        "LD_PRELOAD",
        "LD_LIBRARY_PATH",
        "DYLD_INSERT_LIBRARIES",
        "DYLD_LIBRARY_PATH",
        "DYLD_FRAMEWORK_PATH",
        "BASH_ENV",
        "ENV",
        "PROMPT_COMMAND",
        "IFS"
    ]

    /// Sensitive key substrings that should be stripped before uploading session metadata to iCloud.
    private static let sensitiveKeySubstrings: [String] = [
        "PASSWORD",
        "PASSWD",
        "SECRET",
        "TOKEN",
        "PRIVATE_KEY",
        "API_KEY",
        "ACCESS_KEY",
        "CREDENTIAL",
        "AUTH"
    ]

    /// Validates that `key` is a legal POSIX environment variable identifier (`^[A-Za-z_][A-Za-z0-9_]*$`)
    /// and is not in the restricted dynamic-linker list.
    public static func isValidEnvKey(_ key: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !restrictedKeys.contains(trimmed.uppercased()) else {
            return false
        }
        guard let first = trimmed.unicodeScalars.first,
              (first == "_" || (first >= "A" && first <= "Z") || (first >= "a" && first <= "z")) else {
            return false
        }
        for scalar in trimmed.unicodeScalars.dropFirst() {
            let isAlphaNum = (scalar == "_")
                || (scalar >= "A" && scalar <= "Z")
                || (scalar >= "a" && scalar <= "z")
                || (scalar >= "0" && scalar <= "9")
            if !isAlphaNum {
                return false
            }
        }
        return true
    }

    /// Parses multi-line `KEY=VALUE` text (supporting `#` comments and optional `export ` prefix).
    public static func parseEnvLines(_ text: String) -> (variables: [String: String], invalidKeys: [String]) {
        var variables: [String: String] = [:]
        var invalidKeys: [String] = []

        for rawLine in text.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                continue
            }
            let body: String
            if trimmed.hasPrefix("export ") {
                body = String(trimmed.dropFirst("export ".count)).trimmingCharacters(in: .whitespaces)
            } else {
                body = trimmed
            }

            guard let eqIndex = body.firstIndex(of: "=") else {
                invalidKeys.append(body)
                continue
            }
            let key = String(body[..<eqIndex]).trimmingCharacters(in: .whitespaces)
            var value = String(body[body.index(after: eqIndex)...]).trimmingCharacters(in: .whitespaces)

            if (value.hasPrefix("\"") && value.hasSuffix("\"") && value.count >= 2) ||
               (value.hasPrefix("'") && value.hasSuffix("'") && value.count >= 2) {
                value = String(value.dropFirst().dropLast())
            }

            if isValidEnvKey(key) {
                variables[key] = value
            } else {
                invalidKeys.append(key.isEmpty ? body : key)
            }
        }

        return (variables, invalidKeys)
    }

    /// Formats an environment variable dictionary as sorted `KEY=VALUE` lines.
    public static func formatEnvLines(_ variables: [String: String]) -> String {
        variables
            .sorted(by: { $0.key < $1.key })
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "\n")
    }

    /// Escapes a string for safe inclusion inside single-quoted POSIX shell arguments (`'...'`).
    public static func shellSingleQuoted(_ value: String) -> String {
        let escaped = value.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(escaped)'"
    }

    /// Quotes a remote/local working directory path for `cd`, preserving `$HOME` expansion when the path starts with `~`.
    public static func shellQuotedWorkingDirectory(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "~" {
            return "\"$HOME\""
        }
        if trimmed.hasPrefix("~/") {
            let subpath = String(trimmed.dropFirst(2))
            return subpath.isEmpty ? "\"$HOME\"" : "\"$HOME\"/\(shellSingleQuoted(subpath))"
        }
        return shellSingleQuoted(trimmed)
    }

    /// Builds a composite shell command (`export ... && cd ... && <startupCommand>`) to execute after PTY login.
    public static func buildBootstrapCommand(
        for session: Session,
        includeWorkingDirectory: Bool = true,
        includeEnvExports: Bool = true
    ) -> String? {
        var segments: [String] = []

        if includeEnvExports && !session.environmentVariables.isEmpty {
            let validPairs = session.environmentVariables
                .filter { isValidEnvKey($0.key) }
                .sorted(by: { $0.key < $1.key })
                .map { "\($0.key)=\(shellSingleQuoted($0.value))" }
            if !validPairs.isEmpty {
                segments.append("export " + validPairs.joined(separator: " "))
            }
        }

        if includeWorkingDirectory,
           let rawDir = session.initialWorkingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawDir.isEmpty {
            segments.append("cd \(shellQuotedWorkingDirectory(rawDir))")
        }

        if let rawCmd = session.startupCommand?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawCmd.isEmpty {
            let normalizedCmd = rawCmd
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "; ")
            if !normalizedCmd.isEmpty {
                segments.append(normalizedCmd)
            }
        }

        guard !segments.isEmpty else { return nil }
        return segments.joined(separator: " && ")
    }

    /// Returns true if an environment variable key appears to hold a secret/token/password.
    public static func isSensitiveEnvKey(_ key: String) -> Bool {
        let upper = key.uppercased()
        return sensitiveKeySubstrings.contains(where: { upper.contains($0) })
    }

    /// Strips sensitive environment variables before uploading session metadata to iCloud.
    public static func sanitizeEnvironmentForCloud(_ env: [String: String]) -> [String: String] {
        var safe: [String: String] = [:]
        for (key, value) in env {
            guard isValidEnvKey(key),
                  !isSensitiveEnvKey(key),
                  !value.contains("PRIVATE KEY") else {
                continue
            }
            safe[key] = value
        }
        return safe
    }

    /// Scrubs embedded credentials/tokens/private keys from `ProxyCommand` before iCloud sync or `.aetherpack` sharing.
    public static func sanitizeProxyCommand(_ rawCommand: String?) -> String? {
        guard let trimmed = rawCommand?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        if trimmed.contains("PRIVATE KEY") {
            return nil
        }
        var sanitized = trimmed
        let patterns: [(String, String)] = [
            // Inline URL credentials: http(s)://user:pass@host -> http(s)://user:<REDACTED>@host
            (#"(https?|socks5h?)://([^:\s/@]+):([^@\s]+)@"#, "$1://$2:<REDACTED>@"),
            // key=value secrets
            (#"(?i)\b(password|passwd|secret|token|api[-_]?key|access[-_]?key)\s*=\s*("[^"]*"|'[^']*'|[^\s]+)"#, "$1=<REDACTED>"),
            // CLI flag secrets: --token xxx / --api-key xxx / --password xxx
            (#"(?i)(--?(?:password|passwd|secret|token|api[-_]?key|access[-_]?key))\s+("[^"]*"|'[^']*'|[^\s]+)"#, "$1 <REDACTED>"),
            // Authorization header tokens
            (#"(?i)(authorization\s*:\s*)(?:bearer\s+|basic\s+)?("[^"]*"|'[^']*'|[^\s"']+)"#, "$1<REDACTED>")
        ]
        for (pattern, replacement) in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: []) {
                let nsRange = NSRange(sanitized.startIndex..<sanitized.endIndex, in: sanitized)
                sanitized = regex.stringByReplacingMatches(in: sanitized, options: [], range: nsRange, withTemplate: replacement)
            }
        }
        return sanitized
    }

    // MARK: - Remote In-Memory Shell Integration

    private static let supportedShellNames: [String: RemoteShellKind] = [
        "bash": .bash,
        "zsh": .zsh,
        "fish": .fish
    ]

    /// Detects whether a remote shell path/name corresponds to an interactive bash, zsh, or fish shell.
    public static func detectRemoteShellKind(_ shellIdentifier: String?) -> RemoteShellKind {
        guard let raw = shellIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return .unsupported
        }
        let token = raw.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? raw
        let basename = ((token as NSString).lastPathComponent).lowercased()
        let cleaned = basename.hasPrefix("-") ? String(basename.dropFirst()) : basename
        return supportedShellNames[cleaned] ?? .unsupported
    }

    /// Generates an in-memory (no-disk-write) OSC 133 + OSC 7 shell integration one-liner for interactive remote
    /// `bash`, `zsh`, or `fish` sessions while safely skipping non-POSIX appliances, restricted shells, `csh`, or disabled flags.
    public static func buildRemoteShellIntegrationCommand(
        shell: String?,
        enabled: Bool = true,
        isInteractive: Bool = true,
        isRestrictedOrNonPOSIX: Bool = false
    ) -> String? {
        guard enabled, isInteractive, !isRestrictedOrNonPOSIX else { return nil }
        switch detectRemoteShellKind(shell) {
        case .bash:
            return #"if [ -n "${BASH_VERSION:-}" ]; then case "$-" in *i*) case "$-" in *r*) ;; *) if [ -z "${__apex_si_loaded:-}" ]; then __apex_si_loaded=1; __apex_si_in_cmd=0; __apex_si_in_prompt=0; __apex_si_osc7() { printf '\033]7;file://%s%s\007' "${HOSTNAME:-localhost}" "${PWD}"; }; __apex_si_preexec() { if [ "${__apex_si_in_prompt:-0}" -eq 0 ] && [ "${__apex_si_in_cmd:-0}" -eq 0 ]; then case "${BASH_COMMAND:-}" in __apex_si_*) ;; *) __apex_si_in_cmd=1; printf '\033]133;C;%s\007' "${BASH_COMMAND//$'\n'/ }" ;; esac; fi; }; __apex_si_prompt_pre() { local __ec=$?; __apex_si_in_prompt=1; if [ "${__apex_si_in_cmd:-0}" -eq 1 ]; then __apex_si_in_cmd=0; printf '\033]133;D;%s\007' "$__ec"; fi; }; __apex_si_prompt_post() { __apex_si_in_prompt=0; __apex_si_osc7; printf '\033]133;A\007'; case "${PS1:-}" in *"133;B"*) ;; *) PS1="${PS1}\[\033]133;B\007\]" ;; esac; }; case "$(declare -p PROMPT_COMMAND 2>/dev/null)" in "declare -a"*) PROMPT_COMMAND=(__apex_si_prompt_pre "${PROMPT_COMMAND[@]}" __apex_si_prompt_post) ;; *) if [ -n "${PROMPT_COMMAND:-}" ]; then PROMPT_COMMAND="__apex_si_prompt_pre; ${PROMPT_COMMAND}; __apex_si_prompt_post"; else PROMPT_COMMAND="__apex_si_prompt_pre; __apex_si_prompt_post"; fi ;; esac; trap '__apex_si_preexec' DEBUG; fi ;; esac ;; esac; fi"#
        case .zsh:
            return #"if [[ -n "${ZSH_VERSION:-}" && -o interactive && ! -o restricted && -z "${__apex_si_loaded:-}" ]]; then __apex_si_loaded=1; __apex_si_in_cmd=0; __apex_si_precmd() { local __ec=$?; if [[ "$__apex_si_in_cmd" -eq 1 ]]; then __apex_si_in_cmd=0; builtin printf '\033]133;D;%s\007' "$__ec"; fi; builtin printf '\033]7;file://%s%s\007' "${HOST:-localhost}" "${PWD}"; builtin printf '\033]133;A\007'; if [[ "${PS1:-}" != *"133;B"* ]]; then PS1="${PS1}%{"$'\e]133;B\a'"%}"; fi; }; __apex_si_preexec() { __apex_si_in_cmd=1; local __cmd="${1//$'\n'/ }"; __cmd="${__cmd//$'\r'/ }"; builtin printf '\033]133;C;%s\007' "$__cmd"; }; if autoload -Uz add-zsh-hook 2>/dev/null; then add-zsh-hook precmd __apex_si_precmd; add-zsh-hook preexec __apex_si_preexec; else precmd_functions+=(__apex_si_precmd); preexec_functions+=(__apex_si_preexec); fi; fi"#
        case .fish:
            return #"if status is-interactive; and not set -q __apex_si_loaded; set -g __apex_si_loaded 1; set -g __apex_si_in_cmd 0; function __apex_si_prompt --on-event fish_prompt; set -l __ec $status; if test "$__apex_si_in_cmd" -eq 1; set -g __apex_si_in_cmd 0; printf '\033]133;D;%s\007' $__ec; end; printf '\033]7;file://%s%s\007' (hostname) "$PWD"; printf '\033]133;A\007'; end; function __apex_si_preexec --on-event fish_preexec; set -g __apex_si_in_cmd 1; set -l cmd (string replace -a \n ' ' -- "$argv[1]"); printf '\033]133;C;%s\007' "$cmd"; end; end"#
        case .unsupported:
            return nil
        }
    }
}
