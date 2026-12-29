import Foundation
import ApexCore
import os

#if canImport(Darwin)
import Darwin
#endif

/// Supported local interactive shell flavors for zero-config shell integration.
public enum LocalShellKind: String, Sendable, Equatable {
    case bash
    case zsh
    case fish
    case other
}

/// Prepared launch arguments, environment overrides, and temporary directory for local shell integration.
public struct LocalShellIntegrationPlan: Sendable {
    public let shellKind: LocalShellKind
    public let argv: [String]
    public let environment: [String: String]
    public let tempDirectory: URL?

    public init(shellKind: LocalShellKind, argv: [String], environment: [String: String], tempDirectory: URL?) {
        self.shellKind = shellKind
        self.argv = argv
        self.environment = environment
        self.tempDirectory = tempDirectory
    }
}

/// High-performance local terminal session for macOS using Darwin POSIX PTY and user's default login shell
public final class LocalTerminalSession: SSHSessionProtocol, @unchecked Sendable {
    public let session: Session
    private var autoShellIntegrationOverride: Bool?
    private var sessionShellIntegrationEnabled: Bool?
    private var shellProfileOverride: LocalShellProfile?
    public var autoShellIntegration: Bool {
        get {
            stateLock.withLock {
                autoShellIntegrationOverride
                    ?? sessionShellIntegrationEnabled
                    ?? AppSettings.isAutoShellIntegrationEnabledSync
            }
        }
        set {
            stateLock.withLock {
                autoShellIntegrationOverride = newValue
            }
        }
    }
    
    private let stateLock = NSLock()
    private var pendingAsyncWrites: Int = 0
    private var storedConnectionState: SSHConnectionState = .disconnected
    public private(set) var connectionState: SSHConnectionState {
        get { stateLock.withLock { storedConnectionState } }
        set {
            let handler: (@Sendable (SSHConnectionState) -> Void)? = stateLock.withLock {
                guard storedConnectionState != newValue else { return nil }
                storedConnectionState = newValue
                return stateChangeHandler
            }
            handler?(newValue)
        }
    }
    
    private var outputHandler: (@Sendable (Data) -> Void)?
    private var metricsHandler: (@Sendable (ServerMetricsSnapshot) -> Void)?
    private var directoryChangeHandler: (@Sendable (String) -> Void)?
    private var stateChangeHandler: (@Sendable (SSHConnectionState) -> Void)?
    
    private var ptyMasterFd: Int32 = -1
    private var childPid: pid_t = -1
    private var shellIntegrationTempDir: URL?
    private var currentDimensions: (columns: Int, rows: Int) = (120, 35)
    private var readSource: DispatchSourceRead?
    private var processSource: DispatchSourceProcess?
    private var metricsTimer: Task<Void, Never>?
    private let queue = DispatchQueue(label: "com.apexterm.local-pty", qos: .userInteractive)
    private let inputQueue = DispatchQueue(label: "com.apexterm.local-pty.input", qos: .userInteractive)
    private var directoryStream = DirectoryChangeStreamParser()
    private var prevNet: AgentlessMonitor.NetTickState?
    
    public init(
        session: Session = .local(),
        autoShellIntegration: Bool? = nil,
        shellProfile: LocalShellProfile? = nil
    ) {
        self.session = session
        self.autoShellIntegrationOverride = autoShellIntegration
        self.sessionShellIntegrationEnabled = session.shellIntegrationEnabled
        self.shellProfileOverride = shellProfile
    }

    public func setShellProfile(_ profile: LocalShellProfile?) {
        stateLock.withLock {
            shellProfileOverride = profile
        }
    }

    public func setShellIntegrationEnabled(_ enabled: Bool?) {
        stateLock.withLock {
            sessionShellIntegrationEnabled = enabled
        }
    }
    
    public var wasUserInitiatedDisconnect: Bool { true }
    
    public func setOutputHandler(_ handler: @Sendable @escaping (Data) -> Void) {
        stateLock.withLock { self.outputHandler = handler }
    }
    
    public func setMetricsHandler(_ handler: @Sendable @escaping (ServerMetricsSnapshot) -> Void) {
        stateLock.withLock { self.metricsHandler = handler }
    }
    
    public func setDirectoryChangeHandler(_ handler: @Sendable @escaping (String) -> Void) {
        stateLock.withLock { self.directoryChangeHandler = handler }
    }
    
    public func setStateChangeHandler(_ handler: @Sendable @escaping (SSHConnectionState) -> Void) {
        stateLock.withLock { self.stateChangeHandler = handler }
    }
    
    /// Resolves the local shell executable path according to the active `LocalShellProfile`,
    /// safely falling back to the user's system login shell if any custom or optional shell binary is missing.
    public static func resolveShellPath(for profile: LocalShellProfile = AppSettings.localShellProfileSync) -> String {
        profile.resolveShell().executablePath
    }

    /// Resolves the startup working directory for a local terminal session, honoring per-session
    /// overrides when valid and falling back safely to `$HOME`.
    public static func resolveWorkingDirectory(
        session: Session,
        profile: LocalShellProfile = AppSettings.localShellProfileSync,
        homeDirectory: String = NSHomeDirectory()
    ) -> String {
        profile.resolveWorkingDirectory(
            sessionOverride: session.initialWorkingDirectory,
            homeDirectory: homeDirectory
        ).path
    }
    
    /// Builds the child process environment dictionary for `posix_spawnp`, injecting validated session environment variables.
    public static func buildSpawnEnvironment(
        base: [String: String] = ProcessInfo.processInfo.environment,
        session: Session,
        homeDirectory: String,
        workingDirectory: String,
        shellPath: String? = nil
    ) -> [String: String] {
        var envVars = base
        envVars["TERM"] = "xterm-256color"
        envVars["COLORTERM"] = "truecolor"
        envVars["LANG"] = "en_US.UTF-8"
        envVars["LC_ALL"] = "en_US.UTF-8"
        envVars["HOME"] = homeDirectory
        envVars["PWD"] = workingDirectory
        if let shellPath, !shellPath.isEmpty {
            envVars["SHELL"] = shellPath
        }
        let currentUser = ProcessInfo.processInfo.userName
        if !currentUser.isEmpty {
            envVars["USER"] = currentUser
            envVars["LOGNAME"] = currentUser
        }
        for (key, value) in session.environmentVariables where SessionStartupHelper.isValidEnvKey(key) {
            envVars[key] = value
        }
        return envVars
    }

    public static func detectShellKind(for shellPath: String) -> LocalShellKind {
        let name = (shellPath as NSString).lastPathComponent.lowercased()
        switch name {
        case "bash": return .bash
        case "zsh": return .zsh
        case "fish": return .fish
        default: return .other
        }
    }

    /// Prepares zero-pollution temporary startup files and argv/env overrides for bash, zsh, or fish.
    public static func prepareShellIntegration(
        shellPath: String,
        baseEnvironment: [String: String],
        homeDirectory: String,
        enabled: Bool
    ) -> LocalShellIntegrationPlan {
        let shellName = (shellPath as NSString).lastPathComponent
        let loginArgv0 = "-" + shellName
        let kind = detectShellKind(for: shellPath)
        guard enabled, kind != .other else {
            return LocalShellIntegrationPlan(shellKind: kind, argv: [loginArgv0], environment: baseEnvironment, tempDirectory: nil)
        }

        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("apexterm-si-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            return LocalShellIntegrationPlan(shellKind: kind, argv: [loginArgv0], environment: baseEnvironment, tempDirectory: nil)
        }

        var env = baseEnvironment
        switch kind {
        case .bash:
            let rcURL = tempDir.appendingPathComponent("apexterm.bashrc")
            let rcContent = #"""
            # ApexTerm zero-config Bash Shell Integration
            if [[ -r /etc/profile ]]; then . /etc/profile; fi
            if [[ -r "$HOME/.bash_profile" ]]; then
              . "$HOME/.bash_profile"
            elif [[ -r "$HOME/.bash_login" ]]; then
              . "$HOME/.bash_login"
            elif [[ -r "$HOME/.profile" ]]; then
              . "$HOME/.profile"
            fi
            if [[ -r "$HOME/.bashrc" ]]; then
              if [[ ! -r "$HOME/.bash_profile" ]] || ! grep -q '\.bashrc' "$HOME/.bash_profile" 2>/dev/null; then
                . "$HOME/.bashrc"
              fi
            fi
            if [[ -z "${__apex_si_loaded:-}" ]]; then
              __apex_si_loaded=1
              __apex_si_in_cmd=0
              __apex_si_in_prompt=0
              __apex_si_osc7() {
                printf '\033]7;file://%s%s\007' "${HOSTNAME:-localhost}" "${PWD}"
              }
              __apex_si_preexec() {
                if [[ "$__apex_si_in_prompt" -eq 0 ]] && [[ "${BASH_COMMAND:-}" != "__apex_si_"* ]] && [[ "$__apex_si_in_cmd" -eq 0 ]]; then
                  __apex_si_in_cmd=1
                  printf '\033]133;C;%s\007' "${BASH_COMMAND//$'\n'/ }"
                fi
              }
              __apex_si_prompt_pre() {
                local __ec=$?
                __apex_si_in_prompt=1
                if [[ "$__apex_si_in_cmd" -eq 1 ]]; then
                  __apex_si_in_cmd=0
                  printf '\033]133;D;%s\007' "$__ec"
                fi
              }
              __apex_si_prompt_post() {
                __apex_si_in_prompt=0
                __apex_si_osc7
                printf '\033]133;A\007'
                case "${PS1:-}" in
                  *"133;B"*) ;;
                  *) PS1="${PS1}\[\033]133;B\007\]" ;;
                esac
              }
              if [[ "$(declare -p PROMPT_COMMAND 2>/dev/null)" == "declare -a"* ]]; then
                PROMPT_COMMAND=(__apex_si_prompt_pre "${PROMPT_COMMAND[@]}" __apex_si_prompt_post)
              elif [[ -n "${PROMPT_COMMAND:-}" ]]; then
                PROMPT_COMMAND="__apex_si_prompt_pre; ${PROMPT_COMMAND}; __apex_si_prompt_post"
              else
                PROMPT_COMMAND="__apex_si_prompt_pre; __apex_si_prompt_post"
              fi
              case "${PS1:-}" in
                *"133;B"*) ;;
                *) PS1="${PS1}\[\033]133;B\007\]" ;;
              esac
              trap '__apex_si_preexec' DEBUG
            fi
            """# + "\n"
            do {
                try rcContent.write(to: rcURL, atomically: true, encoding: .utf8)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: rcURL.path)
                // Bash ignores --rcfile when argv[0] begins with '-' (login mode), so pass non-login argv0 and source profiles above.
                return LocalShellIntegrationPlan(
                    shellKind: .bash,
                    argv: [shellName, "--rcfile", rcURL.path, "-i"],
                    environment: env,
                    tempDirectory: tempDir
                )
            } catch {
                try? fm.removeItem(at: tempDir)
                return LocalShellIntegrationPlan(shellKind: .bash, argv: [loginArgv0], environment: baseEnvironment, tempDirectory: nil)
            }

        case .zsh:
            let origZdotdir = baseEnvironment["ZDOTDIR"]
            env["APEX_SI_ZDOTDIR"] = tempDir.path
            if let origZdotdir, !origZdotdir.isEmpty {
                env["APEX_ORIG_ZDOTDIR"] = origZdotdir
            } else {
                env.removeValue(forKey: "APEX_ORIG_ZDOTDIR")
            }
            env["ZDOTDIR"] = tempDir.path

            let zshenvContent = #"""
            __apex_orig_zdotdir="${APEX_ORIG_ZDOTDIR:-$HOME}"
            if [[ -r "$__apex_orig_zdotdir/.zshenv" ]]; then
              ZDOTDIR="$__apex_orig_zdotdir"
              builtin source "$__apex_orig_zdotdir/.zshenv"
            fi
            if [[ -n "${APEX_SI_ZDOTDIR:-}" ]]; then
              ZDOTDIR="$APEX_SI_ZDOTDIR"
            fi
            unset __apex_orig_zdotdir
            """# + "\n"

            let zprofileContent = #"""
            __apex_orig_zdotdir="${APEX_ORIG_ZDOTDIR:-$HOME}"
            if [[ -r "$__apex_orig_zdotdir/.zprofile" ]]; then
              ZDOTDIR="$__apex_orig_zdotdir"
              builtin source "$__apex_orig_zdotdir/.zprofile"
            fi
            if [[ -n "${APEX_SI_ZDOTDIR:-}" ]]; then
              ZDOTDIR="$APEX_SI_ZDOTDIR"
            fi
            unset __apex_orig_zdotdir
            """# + "\n"

            let zshrcContent = #"""
            __apex_orig_zdotdir="${APEX_ORIG_ZDOTDIR:-$HOME}"
            if [[ -r "$__apex_orig_zdotdir/.zshrc" ]]; then
              ZDOTDIR="$__apex_orig_zdotdir"
              builtin source "$__apex_orig_zdotdir/.zshrc"
            fi
            if [[ ! -o login ]]; then
              if [[ -n "${APEX_ORIG_ZDOTDIR:-}" ]]; then
                export ZDOTDIR="$APEX_ORIG_ZDOTDIR"
              else
                unset ZDOTDIR
              fi
              unset APEX_ORIG_ZDOTDIR APEX_SI_ZDOTDIR
            elif [[ -n "${APEX_SI_ZDOTDIR:-}" ]]; then
              ZDOTDIR="$APEX_SI_ZDOTDIR"
            fi
            unset __apex_orig_zdotdir

            if [[ -z "${__apex_si_loaded:-}" ]]; then
              __apex_si_loaded=1
              __apex_si_in_cmd=0
              __apex_si_precmd() {
                local __ec=$?
                if [[ "$__apex_si_in_cmd" -eq 1 ]]; then
                  __apex_si_in_cmd=0
                  builtin printf '\033]133;D;%s\007' "$__ec"
                fi
                builtin printf '\033]7;file://%s%s\007' "${HOST:-localhost}" "${PWD}"
                builtin printf '\033]133;A\007'
                if [[ "${PS1:-}" != *"133;B"* ]]; then
                  PS1="${PS1}%{"$'\e]133;B\a'"%}"
                fi
              }
              __apex_si_preexec() {
                __apex_si_in_cmd=1
                local __cmd="${1//$'\n'/ }"
                __cmd="${__cmd//$'\r'/ }"
                builtin printf '\033]133;C;%s\007' "$__cmd"
              }
              if autoload -Uz add-zsh-hook 2>/dev/null; then
                add-zsh-hook precmd __apex_si_precmd
                add-zsh-hook preexec __apex_si_preexec
              else
                precmd_functions+=(__apex_si_precmd)
                preexec_functions+=(__apex_si_preexec)
              fi
            fi
            """# + "\n"

            let zloginContent = #"""
            __apex_orig_zdotdir="${APEX_ORIG_ZDOTDIR:-$HOME}"
            if [[ -r "$__apex_orig_zdotdir/.zlogin" ]]; then
              ZDOTDIR="$__apex_orig_zdotdir"
              builtin source "$__apex_orig_zdotdir/.zlogin"
            fi
            if [[ -n "${APEX_ORIG_ZDOTDIR:-}" ]]; then
              export ZDOTDIR="$APEX_ORIG_ZDOTDIR"
            else
              unset ZDOTDIR
            fi
            unset APEX_ORIG_ZDOTDIR APEX_SI_ZDOTDIR __apex_orig_zdotdir
            """# + "\n"

            do {
                let files: [(String, String)] = [
                    (".zshenv", zshenvContent),
                    (".zprofile", zprofileContent),
                    (".zshrc", zshrcContent),
                    (".zlogin", zloginContent)
                ]
                for (filename, content) in files {
                    let fileURL = tempDir.appendingPathComponent(filename)
                    try content.write(to: fileURL, atomically: true, encoding: .utf8)
                    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
                }
                return LocalShellIntegrationPlan(
                    shellKind: .zsh,
                    argv: [loginArgv0],
                    environment: env,
                    tempDirectory: tempDir
                )
            } catch {
                try? fm.removeItem(at: tempDir)
                return LocalShellIntegrationPlan(shellKind: .zsh, argv: [loginArgv0], environment: baseEnvironment, tempDirectory: nil)
            }

        case .fish:
            let vendorDir = tempDir.appendingPathComponent("fish/vendor_conf.d", isDirectory: true)
            let scriptURL = vendorDir.appendingPathComponent("apexterm_shell_integration.fish")
            let fishContent = #"""
            if status is-interactive; and not set -q __apex_si_loaded
                set -g __apex_si_loaded 1
                set -g __apex_si_in_cmd 0

                function __apex_si_prompt --on-event fish_prompt
                    set -l __ec $status
                    if test "$__apex_si_in_cmd" -eq 1
                        set -g __apex_si_in_cmd 0
                        printf '\033]133;D;%s\007' $__ec
                    end
                    printf '\033]7;file://%s%s\007' (hostname) "$PWD"
                    printf '\033]133;A\007'
                end

                function __apex_si_preexec --on-event fish_preexec
                    set -g __apex_si_in_cmd 1
                    set -l cmd (string replace -a \n ' ' -- "$argv[1]")
                    printf '\033]133;C;%s\007' "$cmd"
                end
            end
            """# + "\n"
            do {
                try fm.createDirectory(at: vendorDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try fishContent.write(to: scriptURL, atomically: true, encoding: .utf8)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: scriptURL.path)
                let existingXDG = baseEnvironment["XDG_DATA_DIRS"]
                env["XDG_DATA_DIRS"] = (existingXDG?.isEmpty == false)
                    ? "\(tempDir.path):\(existingXDG!)"
                    : "\(tempDir.path):/usr/local/share:/usr/share"
                return LocalShellIntegrationPlan(
                    shellKind: .fish,
                    argv: [loginArgv0],
                    environment: env,
                    tempDirectory: tempDir
                )
            } catch {
                try? fm.removeItem(at: tempDir)
                return LocalShellIntegrationPlan(shellKind: .fish, argv: [loginArgv0], environment: baseEnvironment, tempDirectory: nil)
            }

        case .other:
            try? fm.removeItem(at: tempDir)
            return LocalShellIntegrationPlan(shellKind: .other, argv: [loginArgv0], environment: baseEnvironment, tempDirectory: nil)
        }
    }

    private func cleanupShellIntegrationTempDir() {
        let dir = stateLock.withLock { () -> URL? in
            let d = shellIntegrationTempDir
            shellIntegrationTempDir = nil
            return d
        }
        if let dir {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    public func connect() async throws {
        let needsCleanup = stateLock.withLock {
            ptyMasterFd != -1 || childPid > 0 || readSource != nil || processSource != nil || shellIntegrationTempDir != nil
        }
        if needsCleanup {
            await disconnect()
        }
        stateLock.withLock {
            directoryStream = DirectoryChangeStreamParser()
        }
        
        connectionState = .connecting(step: "启动本地终端...")
        
        var master: Int32 = 0
        let dims = stateLock.withLock { currentDimensions }
        var win = winsize(
            ws_row: UInt16(dims.rows),
            ws_col: UInt16(dims.columns),
            ws_xpixel: 0,
            ws_ypixel: 0
        )

        let activeProfile = stateLock.withLock { shellProfileOverride } ?? AppSettings.localShellProfileSync
        let homeDir = NSHomeDirectory()
        let workingDir = Self.resolveWorkingDirectory(
            session: session,
            profile: activeProfile,
            homeDirectory: homeDir
        )

        let shellPath = Self.resolveShellPath(for: activeProfile)
        let baseEnv = Self.buildSpawnEnvironment(
            session: session,
            homeDirectory: homeDir,
            workingDirectory: workingDir,
            shellPath: shellPath
        )
        let launchPlan = Self.prepareShellIntegration(
            shellPath: shellPath,
            baseEnvironment: baseEnv,
            homeDirectory: homeDir,
            enabled: autoShellIntegration
        )
        let envVars = launchPlan.environment
        stateLock.withLock {
            if let oldDir = shellIntegrationTempDir, oldDir != launchPlan.tempDirectory {
                try? FileManager.default.removeItem(at: oldDir)
            }
            shellIntegrationTempDir = launchPlan.tempDirectory
        }

        var pid: pid_t = 0
        if DistributionChannel.current == .appStore {
            do {
                let spawned = try Self.spawnPTYWithPosixSpawn(
                    shellPath: shellPath,
                    argv: launchPlan.argv,
                    environment: envVars,
                    workingDirectory: workingDir,
                    windowSize: &win
                )
                master = spawned.master
                pid = spawned.pid
            } catch {
                cleanupShellIntegrationTempDir()
                self.connectionState = .failed(error.localizedDescription)
                throw error
            }
        } else {
            // Allocate all C buffers before forkpty so the child executes strictly async-signal-safe calls
            // while acquiring a controlling terminal (/dev/tty) via setsid + TIOCSCTTY.
            let cShell = strdup(shellPath)
            let cWorkingDir = strdup(workingDir)
            let argvCount = launchPlan.argv.count
            let cArgv = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: argvCount + 1)
            for (idx, arg) in launchPlan.argv.enumerated() {
                cArgv[idx] = strdup(arg)
            }
            cArgv[argvCount] = nil
            let cEnvCount = envVars.count
            let cEnvp = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: cEnvCount + 1)
            for (idx, item) in envVars.enumerated() {
                cEnvp[idx] = strdup("\(item.key)=\(item.value)")
            }
            cEnvp[cEnvCount] = nil

            defer {
                if let cShell { free(cShell) }
                if let cWorkingDir { free(cWorkingDir) }
                for idx in 0..<argvCount {
                    if let p = cArgv[idx] { free(p) }
                }
                cArgv.deallocate()
                for idx in 0..<cEnvCount {
                    if let p = cEnvp[idx] { free(p) }
                }
                cEnvp.deallocate()
            }

            pid = forkpty(&master, nil, nil, &win)
            if pid == 0 {
                var mask = sigset_t()
                sigemptyset(&mask)
                sigprocmask(SIG_SETMASK, &mask, nil)
                signal(SIGWINCH, SIG_DFL)
                if let cWorkingDir {
                    _ = chdir(cWorkingDir)
                }
                if let cShell {
                    execve(cShell, cArgv, cEnvp)
                }
                _exit(127)
            }

            guard pid > 0 else {
                cleanupShellIntegrationTempDir()
                let errCode = Int(errno)
                let err = NSError(domain: "ApexLocalTerminal", code: errCode, userInfo: [NSLocalizedDescriptionKey: "无法分配 Darwin PTY (errno: \(errCode))"])
                connectionState = .failed(err.localizedDescription)
                throw err
            }
        }

        // Non-blocking PTY master & close-on-exec so helper spawns never inherit master fd
        let flags = fcntl(master, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(master, F_SETFL, flags | O_NONBLOCK)
        }
        let fdFlags = fcntl(master, F_GETFD, 0)
        if fdFlags >= 0 {
            _ = fcntl(master, F_SETFD, fdFlags | FD_CLOEXEC)
        }
        
        let masterFd = master
        stateLock.withLock {
            self.ptyMasterFd = masterFd
            self.childPid = pid
        }
        
        // Setup read source
        let source = DispatchSource.makeReadSource(fileDescriptor: masterFd, queue: queue)
        source.setEventHandler { [weak self, weak source] in
            guard let self = self else { return }
            var buffer = [UInt8](repeating: 0, count: 16384)
            for _ in 0..<16 {
                let bytesRead = read(masterFd, &buffer, buffer.count)
                if bytesRead > 0 {
                    let data = Data(buffer[0..<bytesRead])
                    let (outHandler, dirHandler, paths) = self.stateLock.withLock { () -> ((@Sendable (Data) -> Void)?, (@Sendable (String) -> Void)?, [String]) in
                        let parsed = self.directoryStream.consume(data)
                        return (self.outputHandler, self.directoryChangeHandler, parsed.paths)
                    }
                    outHandler?(data)
                    for path in paths {
                        dirHandler?(path)
                    }
                } else {
                    let err = errno
                    if bytesRead < 0 && err == EINTR {
                        continue
                    }
                    if NativeSSHSession.shouldKeepReadingAfterReadResult(bytesRead: bytesRead, errnoValue: err) {
                        break
                    }
                    // Atomically clear both `readSource` and `ptyMasterFd` under `stateLock` so
                    // concurrent disconnect/terminate/deinit never double-closes `masterFd`; the
                    // source's cancel handler is the sole closer once resumed.
                    let activeSource = source ?? self.stateLock.withLock { self.readSource }
                    self.stateLock.withLock {
                        if let src = activeSource, self.readSource === src {
                            self.readSource = nil
                            if self.ptyMasterFd == masterFd {
                                self.ptyMasterFd = -1
                            }
                        }
                    }
                    activeSource?.cancel()
                    break
                }
            }
        }
        
        source.setCancelHandler { [weak self] in
            if let self {
                self.stateLock.withLock {
                    if self.ptyMasterFd == masterFd {
                        self.ptyMasterFd = -1
                    }
                }
                close(masterFd)
                self.connectionState = .disconnected
            } else {
                close(masterFd)
            }
        }
        
        // Setup process exit listener: reap child on queue and let readSource drain remaining PTY bytes to EOF.
        let procSource = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
        procSource.setEventHandler { [weak self, weak source] in
            guard let self else { return }
            let (timer, pSrc, exited) = self.stateLock.withLock { () -> (Task<Void, Never>?, DispatchSourceProcess?, Bool) in
                let t = self.metricsTimer; self.metricsTimer = nil
                let p = self.processSource; self.processSource = nil
                let isCurrent = (self.childPid == pid)
                if isCurrent {
                    self.childPid = -1
                }
                return (t, p, isCurrent)
            }
            timer?.cancel()
            pSrc?.cancel()
            if exited {
                var status: Int32 = 0
                _ = waitpid(pid, &status, WNOHANG)
                self.cleanupShellIntegrationTempDir()
                self.queue.asyncAfter(deadline: .now() + .milliseconds(300)) { [weak self, weak source] in
                    guard let self, let source else { return }
                    let pendingRead = self.stateLock.withLock { () -> DispatchSourceRead? in
                        guard self.readSource === source else { return nil }
                        self.readSource = nil
                        if self.ptyMasterFd == masterFd {
                            self.ptyMasterFd = -1
                        }
                        return source
                    }
                    pendingRead?.cancel()
                }
            }
        }
        stateLock.withLock {
            self.readSource = source
            self.processSource = procSource
        }
        source.resume()
        procSource.resume()
        
        self.connectionState = .connected
        startLocalMetricsCollector()
    }

    /// Spawns a child shell attached to a Darwin PTY via `posix_spawnp` (App Store safe).
    /// Opens `ptsname(master)` inside the child's new session via `posix_spawn_file_actions_addopen`
    /// without `O_NOCTTY` so the child acquires a real controlling terminal (`/dev/tty`).
    static func spawnPTYWithPosixSpawn(
        shellPath: String,
        argv: [String],
        environment: [String: String],
        workingDirectory: String,
        windowSize: inout winsize
    ) throws -> (master: Int32, pid: pid_t) {
        var master: Int32 = -1
        var slave: Int32 = -1
        guard openpty(&master, &slave, nil, nil, &windowSize) == 0 else {
            throw NSError(
                domain: "ApexLocalTerminal",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "无法分配 Darwin PTY"]
            )
        }
        defer {
            if slave >= 0 {
                close(slave)
            }
        }

        var slaveNameBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let slavePath: String?
        if ptsname_r(master, &slaveNameBuffer, slaveNameBuffer.count) == 0 {
            let utf8Bytes = slaveNameBuffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
            slavePath = String(decoding: utf8Bytes, as: UTF8.self)
        } else if let rawName = ptsname(master) {
            slavePath = String(cString: rawName)
        } else {
            slavePath = nil
        }

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        if let slavePath, !slavePath.isEmpty {
            // POSIX_SPAWN_SETSID runs before file actions on Darwin; opening the slave tty
            // without O_NOCTTY inside the new session assigns it as the controlling terminal (/dev/tty).
            posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, slavePath, O_RDWR, 0)
            posix_spawn_file_actions_adddup2(&fileActions, STDIN_FILENO, STDOUT_FILENO)
            posix_spawn_file_actions_adddup2(&fileActions, STDIN_FILENO, STDERR_FILENO)
            if slave > STDERR_FILENO {
                posix_spawn_file_actions_addclose(&fileActions, slave)
            }
        } else {
            posix_spawn_file_actions_adddup2(&fileActions, slave, STDIN_FILENO)
            posix_spawn_file_actions_adddup2(&fileActions, slave, STDOUT_FILENO)
            posix_spawn_file_actions_adddup2(&fileActions, slave, STDERR_FILENO)
            if slave > STDERR_FILENO {
                posix_spawn_file_actions_addclose(&fileActions, slave)
            }
        }
        posix_spawn_file_actions_addclose(&fileActions, master)
        posix_spawn_file_actions_addchdir_np(&fileActions, workingDirectory)

        var spawnAttributes: posix_spawnattr_t?
        posix_spawnattr_init(&spawnAttributes)
        defer { posix_spawnattr_destroy(&spawnAttributes) }

        var signalMask = sigset_t()
        sigemptyset(&signalMask)
        posix_spawnattr_setsigmask(&spawnAttributes, &signalMask)
        var defaultSignals = sigset_t()
        sigemptyset(&defaultSignals)
        sigaddset(&defaultSignals, SIGWINCH)
        posix_spawnattr_setsigdefault(&spawnAttributes, &defaultSignals)
        posix_spawnattr_setflags(&spawnAttributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF))

        var cArgs: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) }
        cArgs.append(nil)
        var cEnv: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") }
        cEnv.append(nil)

        var pid: pid_t = 0
        let spawnResult = posix_spawnp(&pid, shellPath, &fileActions, &spawnAttributes, cArgs, cEnv)

        for p in cArgs { if let ptr = p { free(ptr) } }
        for p in cEnv { if let ptr = p { free(ptr) } }

        guard spawnResult == 0 else {
            close(master)
            throw NSError(
                domain: "ApexLocalTerminal",
                code: Int(spawnResult),
                userInfo: [NSLocalizedDescriptionKey: "启动本地 Shell 失败 (code: \(spawnResult))"]
            )
        }
        return (master, pid)
    }

    private static func reapAndKillIfNeeded(pid: pid_t) {
        guard pid > 0 else { return }
        _ = kill(-pid, SIGHUP)
        _ = kill(pid, SIGHUP)
        _ = kill(-pid, SIGTERM)
        _ = kill(pid, SIGTERM)
        var status: Int32 = 0
        var reaped = false
        for _ in 0..<10 {
            let result = waitpid(pid, &status, WNOHANG)
            if result > 0 || (result == -1 && errno == ECHILD) {
                reaped = true
                break
            }
            usleep(5000)
        }
        if !reaped {
            _ = kill(-pid, SIGKILL)
            _ = kill(pid, SIGKILL)
            var bgStatus: Int32 = 0
            while waitpid(pid, &bgStatus, 0) == -1 && errno == EINTR {}
        }
    }
    
    public func terminatePTYProcess() {
        let (timer, procSource, readSrc, pid, fd, tempDir) = stateLock.withLock {
            () -> (Task<Void, Never>?, DispatchSourceProcess?, DispatchSourceRead?, pid_t, Int32, URL?) in
            let t = metricsTimer; metricsTimer = nil
            let pSrc = processSource; processSource = nil
            let rSrc = readSource; readSource = nil
            let child = childPid; childPid = -1
            let master = ptyMasterFd; ptyMasterFd = -1
            let dir = shellIntegrationTempDir; shellIntegrationTempDir = nil
            return (t, pSrc, rSrc, child, master, dir)
        }
        timer?.cancel()
        procSource?.cancel()
        readSrc?.cancel()
        if readSrc == nil, fd != -1 {
            close(fd)
        }
        connectionState = .disconnected

        // Synchronously terminate/reap child process group and clean temp dir so app exit / update relaunch
        // never orphans local shells or leaks `$TMPDIR/apexterm-si-*` directories.
        if pid > 0 {
            Self.reapAndKillIfNeeded(pid: pid)
        }
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    public func disconnect() async {
        let (timer, procSource, readSrc, pid, fd) = stateLock.withLock {
            () -> (Task<Void, Never>?, DispatchSourceProcess?, DispatchSourceRead?, pid_t, Int32) in
            let t = metricsTimer; metricsTimer = nil
            let pSrc = processSource; processSource = nil
            let rSrc = readSource; readSource = nil
            let child = childPid; childPid = -1
            let master = ptyMasterFd; ptyMasterFd = -1
            return (t, pSrc, rSrc, child, master)
        }
        timer?.cancel()
        procSource?.cancel()
        readSrc?.cancel()
        if readSrc == nil, fd != -1 {
            close(fd)
        }
        connectionState = .disconnected

        if pid > 0 {
            await withCheckedContinuation { continuation in
                queue.async {
                    Self.reapAndKillIfNeeded(pid: pid)
                    continuation.resume()
                }
            }
        }
        cleanupShellIntegrationTempDir()
    }
    
    deinit {
        let (timer, procSource, readSrc, pid, fd, tempDir) = stateLock.withLock {
            () -> (Task<Void, Never>?, DispatchSourceProcess?, DispatchSourceRead?, pid_t, Int32, URL?) in
            let t = metricsTimer; metricsTimer = nil
            let pSrc = processSource; processSource = nil
            let rSrc = readSource; readSource = nil
            let child = childPid; childPid = -1
            let master = ptyMasterFd; ptyMasterFd = -1
            let dir = shellIntegrationTempDir; shellIntegrationTempDir = nil
            return (t, pSrc, rSrc, child, master, dir)
        }
        timer?.cancel()
        procSource?.cancel()
        readSrc?.cancel()
        if readSrc == nil, fd != -1 {
            close(fd)
        }
        if pid > 0 {
            var status: Int32 = 0
            let w = waitpid(pid, &status, WNOHANG)
            if w == 0 || (w == -1 && errno == EINTR) {
                _ = kill(-pid, SIGKILL)
                _ = kill(pid, SIGKILL)
                DispatchQueue.global(qos: .utility).async {
                    var bgStatus: Int32 = 0
                    while waitpid(pid, &bgStatus, 0) == -1 && errno == EINTR {}
                }
            }
        }
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }
    
    public func sendInput(_ data: Data) async throws {
        sendInputSync(data)
    }
    
    public func sendInputSync(_ data: Data) {
        guard !data.isEmpty else { return }
        let (descriptor, useAsync): (Int32, Bool) = stateLock.withLock {
            guard ptyMasterFd >= 0 else { return (-1, false) }
            let fd = fcntl(ptyMasterFd, F_DUPFD_CLOEXEC, 0)
            guard fd >= 0 else { return (-1, false) }
            if data.count <= 512 && pendingAsyncWrites == 0 {
                // Reserve ordering slot while fast-path write executes so concurrent callers
                // cannot jump ahead if this write partially succeeds and hits EAGAIN.
                pendingAsyncWrites += 1
                return (fd, false)
            }
            pendingAsyncWrites += 1
            return (fd, true)
        }
        guard descriptor >= 0 else { return }
        if !useAsync {
            // Fast non-blocking write on caller thread (never usleep on main thread).
            // If kernel PTY buffer is full (partial write or EAGAIN), hand off remainder to inputQueue.
            var offset = 0
            var needsAsyncRemainder = false
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                while offset < raw.count {
                    let written = write(descriptor, base.advanced(by: offset), raw.count - offset)
                    if written > 0 {
                        offset += written
                    } else if written < 0 && errno == EINTR {
                        continue
                    } else if written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                        needsAsyncRemainder = true
                        return
                    } else {
                        return
                    }
                }
            }
            if needsAsyncRemainder && offset < data.count {
                let remainder = data.subdata(in: offset..<data.count)
                // Keep the already-incremented `pendingAsyncWrites` reservation until inputQueue finishes.
                inputQueue.async {
                    defer {
                        close(descriptor)
                        self.stateLock.withLock {
                            self.pendingAsyncWrites = max(0, self.pendingAsyncWrites - 1)
                        }
                    }
                    NativeSSHSession.writePTYInput(remainder, to: descriptor)
                }
            } else {
                close(descriptor)
                stateLock.withLock {
                    self.pendingAsyncWrites = max(0, self.pendingAsyncWrites - 1)
                }
            }
        } else {
            inputQueue.async {
                defer {
                    close(descriptor)
                    self.stateLock.withLock {
                        self.pendingAsyncWrites = max(0, self.pendingAsyncWrites - 1)
                    }
                }
                NativeSSHSession.writePTYInput(data, to: descriptor)
            }
        }
    }
    
    public func resizeTerminal(columns: Int, rows: Int) async throws {
        let validCols = max(10, columns)
        let validRows = max(3, rows)
        let (fd, pid) = stateLock.withLock { () -> (Int32, pid_t) in
            currentDimensions = (validCols, validRows)
            return (ptyMasterFd >= 0 ? fcntl(ptyMasterFd, F_DUPFD_CLOEXEC, 0) : -1, childPid)
        }
        guard fd != -1 else { return }
        defer { close(fd) }
        
        var win = winsize(
            ws_row: UInt16(validRows),
            ws_col: UInt16(validCols),
            ws_xpixel: 0,
            ws_ypixel: 0
        )
        _ = ioctl(fd, TIOCSWINSZ, &win)
        if pid > 0 {
            kill(-pid, SIGWINCH)
            kill(pid, SIGWINCH)
        }
    }
    
    // MARK: - Local File System Implementation (Instant Native SFTP)
    
    public static func expandPath(_ path: String) -> String {
        if path == "~" {
            return NSHomeDirectory()
        }
        if path.hasPrefix("~/") {
            return NSHomeDirectory() + "/" + String(path.dropFirst(2))
        }
        return path
    }
    
    public func listDirectory(path: String) async throws -> [SFTPItem] {
        let target = Self.expandPath(path)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: target, isDirectory: &isDir), isDir.boolValue else {
            throw NSError(domain: "ApexLocalTerminal", code: 2, userInfo: [NSLocalizedDescriptionKey: "目录不存在: \(target)"])
        }
        
        let fileNames = try fm.contentsOfDirectory(atPath: target)
        var result: [SFTPItem] = []
        
        for name in fileNames {
            let fullPath = (target as NSString).appendingPathComponent(name)
            do {
                let attrs = try fm.attributesOfItem(atPath: fullPath)
                let type = attrs[.type] as? FileAttributeType
                let isDirectory = type == .typeDirectory
                let isSymlink = type == .typeSymbolicLink
                let size = (attrs[.size] as? UInt64) ?? 0
                let permissions = (attrs[.posixPermissions] as? UInt32) ?? (isDirectory ? 0o755 : 0o644)
                let date = (attrs[.modificationDate] as? Date) ?? Date()
                
                result.append(SFTPItem(
                    name: name,
                    path: fullPath,
                    isDirectory: isDirectory,
                    isSymlink: isSymlink,
                    size: size,
                    permissions: permissions,
                    modificationDate: date
                ))
            } catch {
                // If single file attributes fail (e.g. permission denied), return item with basic info
                result.append(SFTPItem(
                    name: name,
                    path: fullPath,
                    isDirectory: false,
                    isSymlink: false,
                    size: 0,
                    permissions: 0o644,
                    modificationDate: Date()
                ))
            }
        }
        
        // Sort directories first, then alphabetical
        return result.sorted {
            if $0.isDirectory != $1.isDirectory {
                return $0.isDirectory && !$1.isDirectory
            }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
    
    public func downloadFile(remotePath: String, localURL: URL, progress: @Sendable @escaping (Double) -> Void) async throws {
        let sourcePath = Self.expandPath(remotePath)
        let fm = FileManager.default
        if fm.fileExists(atPath: localURL.path) {
            try fm.removeItem(at: localURL)
        }
        try fm.copyItem(atPath: sourcePath, toPath: localURL.path)
        progress(1.0)
    }
    
    public func uploadFile(localURL: URL, remotePath: String, progress: @Sendable @escaping (Double) -> Void) async throws {
        let targetPath = Self.expandPath(remotePath)
        let fm = FileManager.default
        if fm.fileExists(atPath: targetPath) {
            try fm.removeItem(atPath: targetPath)
        }
        try fm.copyItem(atPath: localURL.path, toPath: targetPath)
        progress(1.0)
    }
    
    public func removeFile(remotePath: String) async throws {
        let target = Self.expandPath(remotePath)
        try FileManager.default.removeItem(atPath: target)
    }
    
    public func removeDirectory(remotePath: String, recursive: Bool) async throws {
        let target = Self.expandPath(remotePath)
        if !recursive {
            let entries = try FileManager.default.contentsOfDirectory(atPath: target)
            if !entries.isEmpty {
                throw POSIXError(.ENOTEMPTY)
            }
        }
        try FileManager.default.removeItem(atPath: target)
    }
    
    public func createDirectory(remotePath: String) async throws {
        let target = Self.expandPath(remotePath)
        try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: true)
    }
    
    public func createFile(remotePath: String) async throws {
        let target = Self.expandPath(remotePath)
        guard FileManager.default.createFile(atPath: target, contents: Data()) else {
            throw NSError(domain: "ApexLocalTerminal", code: 3, userInfo: [NSLocalizedDescriptionKey: "创建本地文件失败: \(target)"])
        }
    }
    
    public func rename(oldPath: String, newPath: String) async throws {
        let oldTarget = Self.expandPath(oldPath)
        let newTarget = Self.expandPath(newPath)
        try FileManager.default.moveItem(atPath: oldTarget, toPath: newTarget)
    }
    
    public func changePermissions(remotePath: String, permissions: String) async throws {
        let target = Self.expandPath(remotePath)
        guard let perm = UInt32(permissions, radix: 8) else {
            throw NSError(domain: "ApexLocalTerminal", code: 4, userInfo: [NSLocalizedDescriptionKey: "无效的权限代码: \(permissions)"])
        }
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: perm)], ofItemAtPath: target)
    }
    
    // MARK: - Local Performance Metrics Sampling
    
    private func startLocalMetricsCollector() {
        guard session.agentlessMonitorEnabled else { return }
        let newTask = Task { [weak self] in
            let monitor = AgentlessMonitor()
            while !Task.isCancelled {
                guard let self = self, self.connectionState == .connected else { break }
                let rawOutput = await self.sampleLocalMacOSMetrics()
                if !rawOutput.isEmpty {
                    let (snapshot, handler): (ServerMetricsSnapshot, (@Sendable (ServerMetricsSnapshot) -> Void)?) = self.stateLock.withLock {
                        var net = self.prevNet
                        let snap = monitor.parseMacOSOutput(rawOutput, prevNet: &net)
                        self.prevNet = net
                        return (snap, self.metricsHandler)
                    }
                    handler?(snapshot)
                }
                try? await Task.sleep(nanoseconds: 1_500_000_000) // 1.5s smooth sampling interval
            }
        }
        let previousTimer = stateLock.withLock { () -> Task<Void, Never>? in
            let prev = metricsTimer
            metricsTimer = newTask
            return prev
        }
        previousTimer?.cancel()
    }
    
    private func sampleLocalMacOSMetrics() async -> String {
        struct SampleState {
            var process: Process?
            var cancelled: Bool = false
        }
        let sampleState = OSAllocatedUnfairLock<SampleState>(initialState: SampleState())
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    if sampleState.withLock({ $0.cancelled }) {
                        continuation.resume(returning: "")
                        return
                    }
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: "/bin/sh")
                    process.arguments = ["-c", AgentlessMonitor.macosProbeCommand]
                    let pipe = Pipe()
                    process.standardInput = FileHandle.nullDevice
                    process.standardOutput = pipe
                    process.standardError = FileHandle.nullDevice
                    let alreadyCancelled = sampleState.withLock { st -> Bool in
                        if st.cancelled { return true }
                        st.process = process
                        return false
                    }
                    if alreadyCancelled {
                        try? pipe.fileHandleForWriting.close()
                        continuation.resume(returning: "")
                        return
                    }
                    do {
                        try process.run()
                        try? pipe.fileHandleForWriting.close()
                        if sampleState.withLock({ $0.cancelled }) {
                            Self.terminateProcessSubtree(process)
                        }
                        let data = pipe.fileHandleForReading.readDataToEndOfFile()
                        process.waitUntilExit()
                        let wasCancelled = sampleState.withLock { st -> Bool in
                            st.process = nil
                            return st.cancelled
                        }
                        let output = wasCancelled ? "" : (String(data: data, encoding: .utf8) ?? "")
                        continuation.resume(returning: output)
                    } catch {
                        try? pipe.fileHandleForWriting.close()
                        sampleState.withLock { $0.process = nil }
                        continuation.resume(returning: "")
                    }
                }
            }
        } onCancel: {
            let proc = sampleState.withLock { st -> Process? in
                st.cancelled = true
                return st.process
            }
            if let proc {
                Self.terminateProcessSubtree(proc)
            }
        }
    }
    
    private static func descendantPIDs(of parent: pid_t) -> [pid_t] {
        var children = [pid_t](repeating: 0, count: 64)
        let count = proc_listchildpids(parent, &children, Int32(children.count * MemoryLayout<pid_t>.stride))
        guard count > 0 else { return [] }
        let direct = children.prefix(Int(count)).filter { $0 > 0 }
        return direct.flatMap { [$0] + descendantPIDs(of: $0) }
    }

    private static func terminateProcessSubtree(_ process: Process) {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        guard pid > 0 else { return }
        let descendants = descendantPIDs(of: pid)
        for child in descendants.reversed() {
            _ = kill(child, SIGTERM)
        }
        _ = kill(pid, SIGTERM)
        for _ in 0..<10 where process.isRunning {
            usleep(5_000)
        }
        if process.isRunning {
            for child in descendantPIDs(of: pid).reversed() {
                _ = kill(child, SIGKILL)
            }
            _ = kill(pid, SIGKILL)
        }
    }

    /// Executes a one-shot command locally with real exit code, stderr capture, output cap (without SIGPIPE),
    /// and subtree-safe cancellation support.
    public func executeCommandWithResult(_ command: String) async throws -> SSHCommandResult {
        let processBox = OSAllocatedUnfairLock<Process?>(initialState: nil)
        let cancelledFlag = OSAllocatedUnfairLock(initialState: false)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    if Task.isCancelled || cancelledFlag.withLock({ $0 }) {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    let startedAt = Date()
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: "/bin/sh")
                    process.arguments = ["-c", command]
                    let outPipe = Pipe()
                    let errPipe = Pipe()
                    process.standardInput = FileHandle.nullDevice
                    process.standardOutput = outPipe
                    process.standardError = errPipe
                    let alreadyCancelled = cancelledFlag.withLock { cancelled -> Bool in
                        if cancelled { return true }
                        processBox.withLock { $0 = process }
                        return false
                    }
                    if alreadyCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    do {
                        try process.run()
                        try? outPipe.fileHandleForWriting.close()
                        try? errPipe.fileHandleForWriting.close()
                        if cancelledFlag.withLock({ $0 }) {
                            Self.terminateProcessSubtree(process)
                        }
                        let maxBytes = 512 * 1024
                        let outBox = OSAllocatedUnfairLock(initialState: Data())
                        let errBox = OSAllocatedUnfairLock(initialState: Data())
                        let group = DispatchGroup()
                        group.enter()
                        DispatchQueue.global(qos: .userInitiated).async {
                            defer { group.leave() }
                            var collected = Data()
                            // Continue draining to EOF even after hitting maxBytes so large output
                            // never closes the pipe early and kills the child with SIGPIPE.
                            while let chunk = try? outPipe.fileHandleForReading.read(upToCount: 16_384), !chunk.isEmpty {
                                if collected.count < maxBytes {
                                    let remaining = maxBytes - collected.count
                                    if chunk.count <= remaining {
                                        collected.append(chunk)
                                    } else {
                                        collected.append(chunk.prefix(remaining))
                                    }
                                }
                            }
                            try? outPipe.fileHandleForReading.close()
                            let finalOut = collected
                            outBox.withLock { $0 = finalOut }
                        }
                        group.enter()
                        DispatchQueue.global(qos: .userInitiated).async {
                            defer { group.leave() }
                            var collected = Data()
                            while let chunk = try? errPipe.fileHandleForReading.read(upToCount: 16_384), !chunk.isEmpty {
                                if collected.count < maxBytes {
                                    let remaining = maxBytes - collected.count
                                    if chunk.count <= remaining {
                                        collected.append(chunk)
                                    } else {
                                        collected.append(chunk.prefix(remaining))
                                    }
                                }
                            }
                            try? errPipe.fileHandleForReading.close()
                            let finalErr = collected
                            errBox.withLock { $0 = finalErr }
                        }
                        process.waitUntilExit()
                        group.wait()
                        let stdout = String(decoding: outBox.withLock { $0 }, as: UTF8.self)
                        let stderr = String(decoding: errBox.withLock { $0 }, as: UTF8.self)
                        let durationMs = max(0.0, Date().timeIntervalSince(startedAt) * 1000.0)
                        continuation.resume(returning: SSHCommandResult(stdout: stdout, stderr: stderr, exitCode: process.terminationStatus, durationMs: durationMs))
                    } catch {
                        try? outPipe.fileHandleForWriting.close()
                        try? errPipe.fileHandleForWriting.close()
                        try? outPipe.fileHandleForReading.close()
                        try? errPipe.fileHandleForReading.close()
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancelledFlag.withLock { $0 = true }
            if let proc = processBox.withLock({ $0 }) {
                DispatchQueue.global(qos: .utility).async {
                    Self.terminateProcessSubtree(proc)
                }
            }
        }
    }

    /// Executes a one-shot command locally
    public func executeCommand(_ command: String) async throws -> String {
        let result = try await executeCommandWithResult(command)
        return result.stdout
    }

    public func testConnection() async -> SSHTestConnectionResult {
        return SSHTestConnectionResult(isSuccess: true, latencyMs: 1, serverInfo: "Darwin local shell")
    }
}
