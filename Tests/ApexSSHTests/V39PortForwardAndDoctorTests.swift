import XCTest
import AppKit
import SwiftUI
import Darwin
@testable import ApexCore
@testable import ApexSSH
@testable import ApexUI

final class V39PortForwardAndDoctorTests: XCTestCase {
    private var tempDirectory: URL!

    override func setUp() {
        super.setUp()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("V39PortForwardAndDoctorTests_\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        super.tearDown()
    }

    // MARK: - TC-V39-01: Remote Target Host Normalization

    func testRemoteTargetHostNormalization() {
        XCTAssertEqual(QuickPortForwardPlanner.normalizeRemoteTargetHost("*"), "127.0.0.1")
        XCTAssertEqual(QuickPortForwardPlanner.normalizeRemoteTargetHost("0.0.0.0"), "127.0.0.1")
        XCTAssertEqual(QuickPortForwardPlanner.normalizeRemoteTargetHost("::"), "127.0.0.1")
        XCTAssertEqual(QuickPortForwardPlanner.normalizeRemoteTargetHost("[::]"), "127.0.0.1")
        XCTAssertEqual(QuickPortForwardPlanner.normalizeRemoteTargetHost("::ffff:0.0.0.0"), "127.0.0.1")
        XCTAssertEqual(QuickPortForwardPlanner.normalizeRemoteTargetHost("   "), "127.0.0.1")

        // Explicit loopback & specific bind addresses are preserved cleanly
        XCTAssertEqual(QuickPortForwardPlanner.normalizeRemoteTargetHost("127.0.0.1"), "127.0.0.1")
        XCTAssertEqual(QuickPortForwardPlanner.normalizeRemoteTargetHost("127.0.0.53"), "127.0.0.53")
        XCTAssertEqual(QuickPortForwardPlanner.normalizeRemoteTargetHost("localhost"), "localhost")
        XCTAssertEqual(QuickPortForwardPlanner.normalizeRemoteTargetHost("::1"), "::1")
        XCTAssertEqual(QuickPortForwardPlanner.normalizeRemoteTargetHost("[::1]"), "::1")
        XCTAssertEqual(QuickPortForwardPlanner.normalizeRemoteTargetHost("198.51.100.25"), "198.51.100.25")
        XCTAssertEqual(QuickPortForwardPlanner.normalizeRemoteTargetHost("[2001:db8::9]"), "2001:db8::9")
        XCTAssertEqual(QuickPortForwardPlanner.normalizeRemoteTargetHost("fe80::1%eth0"), "fe80::1")
    }

    // MARK: - TC-V39-02: Optimal Local Port Selection & Collision Avoidance

    func testOptimalLocalPortSelectionAndCollisionAvoidance() throws {
        let session = Session(
            name: "AppNode",
            host: "198.51.100.12",
            port: 22,
            username: "deploy",
            authMethod: .agent
        )
        let otherSessionID = UUID()

        // 1. Unprivileged free port >= 1024 uses remotePort directly
        let nodeItem = ListeningPortItem(proto: "TCP", bindAddress: "0.0.0.0", port: 3000, pid: 101, processName: "node")
        let planDirect = QuickPortForwardPlanner.plan(
            for: session,
            item: nodeItem,
            existingTunnels: [],
            isPortAvailable: { _, _ in true }
        )
        XCTAssertFalse(planDirect.isExistingTunnel)
        XCTAssertEqual(planDirect.localBindHost, "127.0.0.1")
        XCTAssertEqual(planDirect.localBindPort, 3000)
        XCTAssertEqual(planDirect.remoteTargetHost, "127.0.0.1")
        XCTAssertEqual(planDirect.remoteTargetPort, 3000)
        XCTAssertEqual(planDirect.localEndpointDisplay, "127.0.0.1:3000")

        // 2. Privileged port < 1024 allocates deterministic offset >= 1024 (e.g. 80 -> 10080)
        let nginxItem = ListeningPortItem(proto: "TCP", bindAddress: "*", port: 80, pid: 202, processName: "nginx")
        let planPriv = QuickPortForwardPlanner.plan(
            for: session,
            item: nginxItem,
            existingTunnels: [],
            isPortAvailable: { _, _ in true }
        )
        XCTAssertGreaterThanOrEqual(planPriv.localBindPort, 1024)
        XCTAssertEqual(planPriv.localBindPort, 10080)
        XCTAssertEqual(planPriv.remoteTargetHost, "127.0.0.1")
        XCTAssertEqual(planPriv.remoteTargetPort, 80)

        // 3. Port 3000 and 13000 occupied by local OS TCP listener -> deterministically picks 13001
        let busyPorts: Set<Int> = [3000, 13000]
        let planFallback = QuickPortForwardPlanner.plan(
            for: session,
            item: nodeItem,
            existingTunnels: [],
            isPortAvailable: { _, port in !busyPorts.contains(port) }
        )
        XCTAssertEqual(planFallback.localBindPort, 13001)

        // 4. Port 8080 occupied by another session's wildcard/localhost tunnel -> avoids SSHTunnelManager conflict
        let conflictingTunnel = SSHTunnel(
            name: "Other-8080",
            type: .dynamic,
            sessionId: otherSessionID,
            bindHost: "0.0.0.0",
            bindPort: 8080
        )
        let apiItem = ListeningPortItem(proto: "TCP", bindAddress: "198.51.100.25", port: 8080, pid: 303, processName: "traefik")
        let planNoTunnelConflict = QuickPortForwardPlanner.plan(
            for: session,
            item: apiItem,
            existingTunnels: [conflictingTunnel],
            isPortAvailable: { _, _ in true }
        )
        XCTAssertEqual(planNoTunnelConflict.localBindPort, 18080)
        XCTAssertEqual(planNoTunnelConflict.remoteTargetHost, "198.51.100.25")
        XCTAssertFalse(SSHTunnelManager.hasPortConflict(planNoTunnelConflict.tunnel, existing: conflictingTunnel))

        // 5. Real POSIX non-blocking socket bind availability check on 127.0.0.1
        let listener = try EphemeralLoopbackServer(handler: { fd in Darwin.close(fd) })
        defer { listener.stop() }
        XCTAssertFalse(QuickPortForwardPlanner.isLocalPortAvailable(host: "127.0.0.1", port: listener.port))

        let liveBusyItem = ListeningPortItem(proto: "TCP", bindAddress: "127.0.0.1", port: listener.port, pid: 404, processName: "vite")
        let livePlan = QuickPortForwardPlanner.plan(for: session, item: liveBusyItem, existingTunnels: [])
        XCTAssertNotEqual(livePlan.localBindPort, listener.port)
        XCTAssertTrue((1024...65535).contains(livePlan.localBindPort))
    }

    // MARK: - TC-V39-03: Existing Tunnel Detection & Duplicate Prevention

    @MainActor
    func testDuplicateTunnelDetectionAndReuse() throws {
        let manager = SSHTunnelManager(baseDirectory: tempDirectory)
        let session = Session(
            name: "WebServer",
            host: "198.51.100.30",
            port: 22,
            username: "ubuntu",
            authMethod: .agent
        )
        let existing = SSHTunnel(
            name: "vite-5173",
            type: .local,
            sessionId: session.id,
            bindHost: "127.0.0.1",
            bindPort: 15173,
            targetHost: "127.0.0.1",
            targetPort: 5173
        )
        try manager.addTunnel(existing)

        // Wildcard 0.0.0.0:5173 matches existing local forward targeting 127.0.0.1:5173 on same session
        let wildcardVite = ListeningPortItem(proto: "TCP", bindAddress: "0.0.0.0", port: 5173, pid: 500, processName: "vite")
        let plan = QuickPortForwardPlanner.plan(
            for: session,
            item: wildcardVite,
            existingTunnels: manager.tunnels,
            isPortAvailable: { _, _ in true }
        )
        XCTAssertTrue(plan.isExistingTunnel)
        XCTAssertEqual(plan.tunnel.id, existing.id)
        XCTAssertEqual(plan.localBindPort, 15173)
        XCTAssertEqual(plan.browserURL?.absoluteString, "http://127.0.0.1:15173")

        // Remote (-R) tunnel or different session ID does NOT match
        let otherSession = Session(name: "Other", host: "203.0.113.50", port: 22, username: "ubuntu")
        let otherPlan = QuickPortForwardPlanner.plan(
            for: otherSession,
            item: wildcardVite,
            existingTunnels: manager.tunnels,
            isPortAvailable: { _, _ in true }
        )
        XCTAssertFalse(otherPlan.isExistingTunnel)
        XCTAssertNotEqual(otherPlan.tunnel.id, existing.id)

        // Protocol filter: TCP supported, UDP not supported for SSH -L
        XCTAssertTrue(QuickPortForwardPlanner.supportsLocalForwarding(proto: "TCP"))
        XCTAssertTrue(QuickPortForwardPlanner.supportsLocalForwarding(proto: "tcp6"))
        XCTAssertFalse(QuickPortForwardPlanner.supportsLocalForwarding(proto: "UDP"))
    }

    // MARK: - TC-V39-04: Web-Friendly Port/Process Detection & Browser URL Generation

    func testWebFriendlyPortAndProcessDetectionAndSafeBrowserURL() {
        let httpPorts = [80, 3000, 3001, 4000, 4200, 5000, 5173, 5174, 8000, 8080, 8081, 8888, 9000, 9090]
        for port in httpPorts {
            XCTAssertTrue(QuickPortForwardPlanner.isWebFriendly(remotePort: port, processName: "customd"), "Port \(port) should be web-friendly")
            let url = QuickPortForwardPlanner.browserURL(localPort: 12000 + port, remotePort: port, processName: "customd")
            XCTAssertEqual(url?.absoluteString, "http://127.0.0.1:\(12000 + port)")
        }

        // HTTPS ports 443 and 8443 -> https://127.0.0.1:<localPort>
        XCTAssertEqual(
            QuickPortForwardPlanner.browserURL(localPort: 10443, remotePort: 443, processName: "unknown")?.absoluteString,
            "https://127.0.0.1:10443"
        )
        XCTAssertEqual(
            QuickPortForwardPlanner.browserURL(localPort: 8443, remotePort: 8443, processName: "unknown")?.absoluteString,
            "https://127.0.0.1:8443"
        )

        // Web-friendly process names on custom ports
        let webProcesses = ["nginx", "node", "vite", "python3", "caddy", "traefik", "grafana-server", "prometheus"]
        for proc in webProcesses {
            XCTAssertTrue(QuickPortForwardPlanner.isWebFriendly(remotePort: 7777, processName: proc), "Process \(proc) should be web-friendly")
            XCTAssertEqual(
                QuickPortForwardPlanner.browserURL(localPort: 7777, remotePort: 7777, processName: proc)?.absoluteString,
                "http://127.0.0.1:7777"
            )
        }

        // Non-web ports and processes return nil URL
        XCTAssertFalse(QuickPortForwardPlanner.isWebFriendly(remotePort: 6379, processName: "redis-server"))
        XCTAssertNil(QuickPortForwardPlanner.browserURL(localPort: 6379, remotePort: 6379, processName: "redis-server"))
        XCTAssertFalse(QuickPortForwardPlanner.isWebFriendly(remotePort: 22, processName: "sshd"))
        XCTAssertNil(QuickPortForwardPlanner.browserURL(localPort: 10022, remotePort: 22, processName: "sshd"))
    }

    // MARK: - TC-V39-05: Doctor Stage 1 — Local Config, 0644 Key Hygiene & Jump Cycle

    func testDoctorStage1LocalConfigAndKeyPermissionsHygiene() async throws {
        // 1. World-readable 0644 private key flagged with exact chmod 600 fix
        let badKeyURL = tempDirectory.appendingPathComponent("test_ed25519_0644")
        try Data("mock-openssh-key-material".utf8).write(to: badKeyURL)
        XCTAssertEqual(chmod(badKeyURL.path, 0o644), 0)

        let insecureKeySession = Session(
            name: "InsecureKeyHost",
            host: "198.51.100.40",
            port: 22,
            username: "admin",
            authMethod: .privateKey(keychainRef: badKeyURL.path, passphraseRef: nil)
        )

        let mockDriver = MockSSHDoctorProbeDriver()
        let doctor = SSHConnectionDoctor(driver: mockDriver)
        let report0644 = await doctor.diagnose(session: insecureKeySession)

        let stage1Bad = try XCTUnwrap(report0644.stage(.localConfigAndKeyHygiene))
        XCTAssertEqual(stage1Bad.status, .failed)
        XCTAssertTrue(stage1Bad.detail.contains("0644"))
        let remediation = try XCTUnwrap(stage1Bad.remediation)
        XCTAssertTrue(remediation.contains("chmod 600"), "Expected exact chmod 600 remediation, got: \(remediation)")
        XCTAssertTrue(remediation.contains(badKeyURL.lastPathComponent))

        // Fix permission to 0600 -> Stage 1 passes!
        XCTAssertEqual(chmod(badKeyURL.path, 0o600), 0)
        let report0600 = await doctor.diagnose(session: insecureKeySession)
        XCTAssertEqual(report0600.stage(.localConfigAndKeyHygiene)?.status, .passed)

        // 0400 read-only owner key also passes Stage 1!
        XCTAssertEqual(chmod(badKeyURL.path, 0o400), 0)
        let report0400 = await doctor.diagnose(session: insecureKeySession)
        XCTAssertEqual(report0400.stage(.localConfigAndKeyHygiene)?.status, .passed)
        _ = chmod(badKeyURL.path, 0o600)

        // 2. Invalid leading-dash host blocks network probes (Stages 2..5 skipped)
        let injectionSession = Session(
            name: "BadHost",
            host: "-oProxyCommand=evil",
            port: 22,
            username: "root",
            authMethod: .agent
        )
        var trackerDriver = MockSSHDoctorProbeDriver()
        trackerDriver.environment = ["SSH_AUTH_SOCK": badKeyURL.path]
        let injectionReport = await SSHConnectionDoctor(driver: trackerDriver).diagnose(session: injectionSession)
        XCTAssertEqual(injectionReport.stage(.localConfigAndKeyHygiene)?.status, .failed)
        XCTAssertEqual(injectionReport.stage(.dnsResolution)?.status, .skipped)
        XCTAssertEqual(injectionReport.stage(.tcpHandshake)?.status, .skipped)
        XCTAssertEqual(injectionReport.stage(.sshProtocolBanner)?.status, .skipped)
        XCTAssertEqual(injectionReport.stage(.authAndHostKeyProbe)?.status, .skipped)

        // 3. Jump Host cycle detection in Stage 1
        let idA = UUID()
        let idB = UUID()
        let hopA = Session(id: idA, name: "HopA", host: "198.51.100.1", port: 22, username: "ops", authMethod: .password(keychainRef: "pw"), jumpServerChain: [idB])
        let hopB = Session(id: idB, name: "HopB", host: "198.51.100.2", port: 22, username: "ops", authMethod: .password(keychainRef: "pw"), jumpServerChain: [idA])
        let cycleReport = await doctor.diagnose(session: hopA, availableSessions: [hopA, hopB])
        XCTAssertEqual(cycleReport.stage(.localConfigAndKeyHygiene)?.status, .failed)
        XCTAssertEqual(cycleReport.stage(.dnsResolution)?.status, .skipped)
    }

    // MARK: - TC-V39-06: Doctor Stage 2 — DNS Resolution & Live getaddrinfo

    func testDoctorStage2DNSResolutionAndLiveLoopback() async throws {
        let session = Session(
            name: "DualStack",
            host: "ssh.example.test",
            port: 22,
            username: "ops",
            authMethod: .password(keychainRef: "ref")
        )

        var okDriver = MockSSHDoctorProbeDriver()
        okDriver.dnsResult = .success(
            SSHDoctorDNSResult(
                ipv4Addresses: ["198.51.100.88"],
                ipv6Addresses: ["2001:db8::88"],
                durationMs: 12
            )
        )
        let okReport = await SSHConnectionDoctor(driver: okDriver).diagnose(session: session)
        let dnsStage = try XCTUnwrap(okReport.stage(.dnsResolution))
        XCTAssertEqual(dnsStage.status, .passed)
        XCTAssertEqual(dnsStage.latencyMs, 12)
        XCTAssertEqual(okReport.resolvedAddresses, ["198.51.100.88", "2001:db8::88"])

        // DNS failure halts before Stage 3/4/5
        var failDriver = MockSSHDoctorProbeDriver()
        failDriver.dnsResult = .failure(SSHDoctorProbeError(message: "nodename nor servname provided, or not known"))
        let failReport = await SSHConnectionDoctor(driver: failDriver).diagnose(session: session)
        XCTAssertEqual(failReport.stage(.dnsResolution)?.status, .failed)
        XCTAssertEqual(failReport.stage(.tcpHandshake)?.status, .skipped)
        XCTAssertEqual(failReport.stage(.sshProtocolBanner)?.status, .skipped)
        XCTAssertEqual(failReport.stage(.authAndHostKeyProbe)?.status, .skipped)

        // Live getaddrinfo driver resolves loopback off-main-thread
        let liveDriver = LiveSSHDoctorProbeDriver()
        let liveDNS = try await liveDriver.resolveDNS(host: "127.0.0.1", port: 22)
        XCTAssertTrue(liveDNS.ipv4Addresses.contains("127.0.0.1"))
        XCTAssertGreaterThanOrEqual(liveDNS.durationMs, 0)
    }

    // MARK: - TC-V39-07: Doctor Stage 3 — Non-Blocking TCP Handshake & RTT

    func testDoctorStage3TCPHandshakeProbeAndLiveNonBlockingSocket() async throws {
        let server = try EphemeralLoopbackServer { clientFd in
            Darwin.close(clientFd)
        }
        let openPort = server.port
        let liveDriver = LiveSSHDoctorProbeDriver()

        let tcpOK = try await liveDriver.probeTCPHandshake(
            addresses: ["127.0.0.1"],
            host: "127.0.0.1",
            port: openPort,
            timeoutSeconds: 2.0
        )
        XCTAssertGreaterThanOrEqual(tcpOK.rttMs, 0)

        // Stop listener -> port closed -> non-blocking connect fails cleanly with connection refused
        server.stop()
        do {
            _ = try await liveDriver.probeTCPHandshake(
                addresses: ["127.0.0.1"],
                host: "127.0.0.1",
                port: openPort,
                timeoutSeconds: 1.0
            )
            XCTFail("Expected TCP probe to fail on closed port")
        } catch {
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }
    }

    // MARK: - TC-V39-08: Doctor Stage 4 — SSH Protocol Banner vs HTTP / Proxy Drop

    func testDoctorStage4SSHBannerClassificationAndLiveBannerRead() async throws {
        let liveDriver = LiveSSHDoctorProbeDriver()

        // 1. Live SSH-2.0 banner server
        let sshServer = try EphemeralLoopbackServer { clientFd in
            let banner = Array("SSH-2.0-OpenSSH_9.7p1\r\n".utf8)
            _ = banner.withUnsafeBytes { ptr in
                ptr.baseAddress.map { Darwin.write(clientFd, $0, banner.count) }
            }
            usleep(30_000)
            Darwin.close(clientFd)
        }
        defer { sshServer.stop() }

        let sshBannerOutcome = await liveDriver.probeSSHBanner(
            addresses: ["127.0.0.1"],
            host: "127.0.0.1",
            port: sshServer.port,
            timeoutSeconds: 2.0
        )
        let classifiedSSH = SSHConnectionDoctor.evaluateBannerStage(sshBannerOutcome)
        XCTAssertEqual(classifiedSSH.status, .passed)
        XCTAssertTrue(classifiedSSH.detail.contains("SSH-2.0-OpenSSH_9.7p1"))

        // 2. Live HTTP server on wrong port
        let httpServer = try EphemeralLoopbackServer { clientFd in
            let resp = Array("HTTP/1.1 400 Bad Request\r\nServer: nginx\r\n\r\n".utf8)
            _ = resp.withUnsafeBytes { ptr in
                ptr.baseAddress.map { Darwin.write(clientFd, $0, resp.count) }
            }
            usleep(30_000)
            Darwin.close(clientFd)
        }
        defer { httpServer.stop() }

        let httpBannerOutcome = await liveDriver.probeSSHBanner(
            addresses: ["127.0.0.1"],
            host: "127.0.0.1",
            port: httpServer.port,
            timeoutSeconds: 2.0
        )
        let classifiedHTTP = SSHConnectionDoctor.evaluateBannerStage(httpBannerOutcome)
        XCTAssertEqual(classifiedHTTP.status, .failed)
        XCTAssertTrue(classifiedHTTP.detail.localizedCaseInsensitiveContains("HTTP"))
        XCTAssertNotNil(classifiedHTTP.remediation)

        // 3. Live TCP proxy drop (accept + immediate close / EOF)
        let dropServer = try EphemeralLoopbackServer { clientFd in
            Darwin.close(clientFd)
        }
        defer { dropServer.stop() }

        let dropOutcome = await liveDriver.probeSSHBanner(
            addresses: ["127.0.0.1"],
            host: "127.0.0.1",
            port: dropServer.port,
            timeoutSeconds: 2.0
        )
        let classifiedDrop = SSHConnectionDoctor.evaluateBannerStage(dropOutcome)
        XCTAssertEqual(classifiedDrop.status, .failed)
        XCTAssertNotNil(classifiedDrop.remediation)
    }

    // MARK: - TC-V39-09: Doctor Stage 5 — Auth, HostKey Mismatch & Algorithm Negotiation Classification

    func testDoctorStage5AuthAndHostKeyClassifications() async throws {
        let keyURL = tempDirectory.appendingPathComponent("valid_key")
        try Data("key".utf8).write(to: keyURL)
        _ = chmod(keyURL.path, 0o600)

        let session = Session(
            name: "ProdTarget",
            host: "198.51.100.55",
            port: 2222,
            username: "deploy",
            authMethod: .privateKey(keychainRef: keyURL.path, passphraseRef: nil)
        )

        // Verify non-interactive BatchMode=yes & ConnectTimeout=4 CLI args
        let cliArgs = SSHConnectionDoctor.buildAuthProbeArguments(
            for: session,
            resolvedJumpHops: [],
            timeoutSeconds: 4
        )
        XCTAssertTrue(cliArgs.contains("BatchMode=yes"))
        XCTAssertTrue(cliArgs.contains("ConnectTimeout=4"))
        XCTAssertTrue(cliArgs.contains("deploy@198.51.100.55"))

        // 1. Host key verification failed (MITM / KnownHosts conflict)
        var mitmDriver = MockSSHDoctorProbeDriver()
        mitmDriver.authResult = SSHDoctorAuthProbeOutput(
            exitCode: 255,
            stderr: """
            @@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
            @    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @
            @@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
            Host key verification failed.
            """,
            durationMs: 45
        )
        let mitmReport = await SSHConnectionDoctor(driver: mitmDriver).diagnose(session: session)
        let stage5MITM = try XCTUnwrap(mitmReport.stage(.authAndHostKeyProbe))
        XCTAssertEqual(stage5MITM.status, .failed)
        XCTAssertEqual(mitmReport.authClassification, .hostKeyMismatch)
        XCTAssertNotNil(stage5MITM.remediation)

        // 2. Permission denied (publickey,password) -> extracts accepted auth methods
        var permDriver = MockSSHDoctorProbeDriver()
        permDriver.authResult = SSHDoctorAuthProbeOutput(
            exitCode: 255,
            stderr: "deploy@198.51.100.55: Permission denied (publickey,password).",
            durationMs: 62
        )
        let permReport = await SSHConnectionDoctor(driver: permDriver).diagnose(session: session)
        let stage5Perm = try XCTUnwrap(permReport.stage(.authAndHostKeyProbe))
        XCTAssertEqual(stage5Perm.status, .failed)
        XCTAssertEqual(permReport.authClassification, .permissionDenied(acceptedMethods: ["publickey", "password"]))
        XCTAssertTrue(stage5Perm.detail.contains("publickey,password"))

        // 3. No matching host key type -> suggests -o HostKeyAlgorithms=...
        var algDriver = MockSSHDoctorProbeDriver()
        algDriver.authResult = SSHDoctorAuthProbeOutput(
            exitCode: 255,
            stderr: "Unable to negotiate with 198.51.100.55 port 2222: no matching host key type found. Their offer: ssh-rsa,ssh-dss",
            durationMs: 38
        )
        let algReport = await SSHConnectionDoctor(driver: algDriver).diagnose(session: session)
        let stage5Alg = try XCTUnwrap(algReport.stage(.authAndHostKeyProbe))
        XCTAssertEqual(stage5Alg.status, .failed)
        XCTAssertTrue(stage5Alg.remediation?.contains("HostKeyAlgorithms") == true)

        // 3b. No matching key exchange -> suggests KexAlgorithms / HostKeyAlgorithms
        var kexDriver = MockSSHDoctorProbeDriver()
        kexDriver.authResult = SSHDoctorAuthProbeOutput(
            exitCode: 255,
            stderr: "Unable to negotiate with 198.51.100.55 port 2222: no matching key exchange method found. Their offer: diffie-hellman-group14-sha1",
            durationMs: 34
        )
        let kexReport = await SSHConnectionDoctor(driver: kexDriver).diagnose(session: session)
        let stage5Kex = try XCTUnwrap(kexReport.stage(.authAndHostKeyProbe))
        XCTAssertEqual(stage5Kex.status, .failed)
        XCTAssertTrue(stage5Kex.remediation?.contains("KexAlgorithms") == true)

        // 3c. Password session against publickey-only server -> flags password auth disabled
        let pwOnlySession = Session(
            name: "PasswordAttempt",
            host: "198.51.100.55",
            port: 2222,
            username: "deploy",
            authMethod: .password(keychainRef: "ref")
        )
        var pubkeyOnlyDriver = MockSSHDoctorProbeDriver()
        pubkeyOnlyDriver.authResult = SSHDoctorAuthProbeOutput(
            exitCode: 255,
            stderr: "deploy@198.51.100.55: Permission denied (publickey).",
            durationMs: 29
        )
        let pwRejectedReport = await SSHConnectionDoctor(driver: pubkeyOnlyDriver).diagnose(session: pwOnlySession)
        XCTAssertEqual(pwRejectedReport.stage(.authAndHostKeyProbe)?.status, .failed)
        XCTAssertEqual(pwRejectedReport.authClassification, .permissionDenied(acceptedMethods: ["publickey"]))

        // 4. Full success (exitCode == 0)
        var okDriver = MockSSHDoctorProbeDriver()
        okDriver.authResult = SSHDoctorAuthProbeOutput(exitCode: 0, stderr: "", durationMs: 80)
        let okReport = await SSHConnectionDoctor(driver: okDriver).diagnose(session: session)
        XCTAssertEqual(okReport.stage(.authAndHostKeyProbe)?.status, .passed)
        XCTAssertEqual(okReport.authClassification, .authenticated)
        XCTAssertTrue(okReport.isHealthy)
    }

    // MARK: - TC-V39-10: Cancellation Safety & Redacted Markdown Report

    func testDoctorCancellationSafetyAndMarkdownRedaction() async throws {
        let secretSession = Session(
            name: "CoreDB",
            host: "db-secret.internal.example",
            port: 22022,
            username: "superops",
            authMethod: .password(keychainRef: "ref")
        )

        var driver = MockSSHDoctorProbeDriver()
        driver.dnsResult = .success(
            SSHDoctorDNSResult(
                ipv4Addresses: ["198.51.100.99"],
                ipv6Addresses: ["2001:db8::abcd"],
                durationMs: 9
            )
        )
        driver.authResult = SSHDoctorAuthProbeOutput(
            exitCode: 255,
            stderr: "superops@db-secret.internal.example: Permission denied (publickey,password).",
            durationMs: 51
        )

        let report = await SSHConnectionDoctor(driver: driver).diagnose(session: secretSession)
        let redactedMD = report.formatMarkdownReport(redacted: true)
        XCTAssertFalse(redactedMD.contains("db-secret.internal.example"), "Host must be redacted")
        XCTAssertFalse(redactedMD.contains("superops"), "Username must be redacted")
        XCTAssertFalse(redactedMD.contains("198.51.100.99"), "Resolved IPv4 must be redacted")
        XCTAssertFalse(redactedMD.contains("2001:db8::abcd"), "Resolved IPv6 must be redacted")
        XCTAssertTrue(redactedMD.contains("publickey,password"), "Accepted auth methods should remain visible")

        let rawMD = report.formatMarkdownReport(redacted: false)
        XCTAssertTrue(rawMD.contains("db-secret.internal.example"))
        XCTAssertTrue(rawMD.contains("superops"))
        XCTAssertTrue(rawMD.contains("198.51.100.99"))

        // Case-insensitive username scrubbing (e.g. username "ubuntu" in "Ubuntu-3ubuntu13.5" banner, and "user" vs <REDACTED_USER>)
        let ubuntuSession = Session(
            name: "UbuntuNode",
            host: "198.51.100.77",
            port: 22,
            username: "ubuntu",
            authMethod: .agent
        )
        var ubuntuDriver = MockSSHDoctorProbeDriver()
        ubuntuDriver.bannerResult = .banner("SSH-2.0-OpenSSH_9.6p1 Ubuntu-3ubuntu13.5\r\n", durationMs: 7)
        let ubuntuReport = await SSHConnectionDoctor(driver: ubuntuDriver).diagnose(session: ubuntuSession)
        let ubuntuRedacted = ubuntuReport.formatMarkdownReport(redacted: true)
            .replacingOccurrences(of: "<REDACTED_USER>", with: "")
            .replacingOccurrences(of: "<REDACTED_HOST>", with: "")
            .replacingOccurrences(of: "<REDACTED_IP>", with: "")
        XCTAssertFalse(ubuntuRedacted.localizedCaseInsensitiveContains("ubuntu"))

        let userSession = Session(
            name: "GenericNode",
            host: "198.51.100.78",
            port: 22,
            username: "user",
            authMethod: .agent
        )
        let userReport = await SSHConnectionDoctor(driver: ubuntuDriver).diagnose(session: userSession)
        let userRedacted = userReport.formatMarkdownReport(redacted: true)
        XCTAssertTrue(userRedacted.contains("<REDACTED_USER>@<REDACTED_HOST>:22"))
        XCTAssertFalse(
            userRedacted
                .replacingOccurrences(of: "<REDACTED_USER>", with: "")
                .localizedCaseInsensitiveContains("user")
        )

        // Cancellation test: slow stage cancelled midway finishes promptly without hanging
        var slowDriver = MockSSHDoctorProbeDriver()
        slowDriver.artificialDelayNanoseconds = 3_000_000_000
        let slowDoctor = SSHConnectionDoctor(driver: slowDriver)
        let start = DispatchTime.now().uptimeNanoseconds
        let task = Task {
            await slowDoctor.diagnose(session: secretSession)
        }
        try? await Task.sleep(nanoseconds: 60_000_000)
        task.cancel()
        let cancelledReport = await task.value
        let elapsedMs = (DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        XCTAssertLessThan(elapsedMs, 1_500, "Cancelled diagnostic task must exit promptly")
        XCTAssertTrue(cancelledReport.isCancelled)
    }

    // MARK: - TC-V39-11: SwiftUI Hosting & Window Guard Verification

    @MainActor
    func testUIHostingConnectionDoctorSheetAndProcessInspector() {
        let session = Session(
            name: "WebEdge",
            host: "203.0.113.10",
            port: 22,
            username: "deploy",
            authMethod: .password(keychainRef: "pw")
        )
        let doctor = SSHConnectionDoctor(driver: MockSSHDoctorProbeDriver())
        let sheet = ConnectionDoctorSheet(
            session: session,
            availableSessions: [session],
            doctor: doctor
        )
        let sheetHost = NSHostingView(rootView: sheet.apexTheme())
        sheetHost.frame = NSRect(x: 0, y: 0, width: 620, height: 520)
        sheetHost.layoutSubtreeIfNeeded()
        XCTAssertEqual(sheetHost.frame.width, 620)

        let inspector = ProcessInspectorView(
            session: session,
            sshClient: nil,
            isPresented: .constant(true)
        )
        let inspectorHost = NSHostingView(rootView: inspector.apexTheme())
        inspectorHost.frame = NSRect(x: 0, y: 0, width: 840, height: 560)
        inspectorHost.layoutSubtreeIfNeeded()
        XCTAssertEqual(inspectorHost.frame.width, 840)

        // WorkspaceView in failed connection state & non-key window notification guard
        let store = SessionStore(baseDirectory: tempDirectory)
        store.sessions = [session]
        let mockClient = MockSSHSession(session: session)
        let tab = TerminalTabItem(session: session, sshClient: mockClient)
        defer { tab.tearDown() }
        tab.activePane?.connectionState = .failed("Connection refused")

        let workspace = WorkspaceView(
            store: store,
            activeTabs: .constant([tab]),
            selectedTabId: .constant(tab.id)
        )
        let workspaceHost = NSHostingView(rootView: workspace.apexTheme())
        workspaceHost.frame = NSRect(x: 0, y: 0, width: 920, height: 600)
        workspaceHost.layoutSubtreeIfNeeded()

        // Posting notification to an unattached (non-key) hosting view is safely ignored by isKeyWindow guard
        NotificationCenter.default.post(name: WorkspaceView.openConnectionDoctorNotification, object: session)
        workspaceHost.layoutSubtreeIfNeeded()
        XCTAssertEqual(workspaceHost.frame.width, 920)
    }
}

// MARK: - Test Fixtures

private struct SSHDoctorProbeError: LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
}

private struct MockSSHDoctorProbeDriver: SSHDoctorProbeDriver {
    var environment: [String: String] = [:]
    var dnsResult: Result<SSHDoctorDNSResult, Error> = .success(
        SSHDoctorDNSResult(ipv4Addresses: ["198.51.100.10"], ipv6Addresses: [], durationMs: 4)
    )
    var tcpResult: Result<SSHDoctorTCPResult, Error> = .success(
        SSHDoctorTCPResult(connectedAddress: "198.51.100.10", rttMs: 18)
    )
    var bannerResult: SSHDoctorBannerProbeResult = .banner("SSH-2.0-OpenSSH_9.6", durationMs: 21)
    var authResult: SSHDoctorAuthProbeOutput = SSHDoctorAuthProbeOutput(exitCode: 0, stderr: "", durationMs: 40)
    var artificialDelayNanoseconds: UInt64 = 0

    func inspectFile(atPath path: String) -> SSHDoctorFileMetadata {
        LiveSSHDoctorProbeDriver().inspectFile(atPath: path)
    }

    func environmentVariable(_ name: String) -> String? {
        environment[name]
    }

    func resolveDNS(host: String, port: Int) async throws -> SSHDoctorDNSResult {
        if artificialDelayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: artificialDelayNanoseconds)
        }
        try Task.checkCancellation()
        return try dnsResult.get()
    }

    func probeTCPHandshake(
        addresses: [String],
        host: String,
        port: Int,
        timeoutSeconds: TimeInterval
    ) async throws -> SSHDoctorTCPResult {
        if artificialDelayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: artificialDelayNanoseconds)
        }
        try Task.checkCancellation()
        return try tcpResult.get()
    }

    func probeSSHBanner(
        addresses: [String],
        host: String,
        port: Int,
        timeoutSeconds: TimeInterval
    ) async -> SSHDoctorBannerProbeResult {
        if artificialDelayNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: artificialDelayNanoseconds)
        }
        if Task.isCancelled {
            return .error("已取消", durationMs: 0)
        }
        return bannerResult
    }

    func probeSSHAuth(
        session: Session,
        resolvedJumpHops: [Session],
        timeoutSeconds: Int
    ) async -> SSHDoctorAuthProbeOutput {
        if artificialDelayNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: artificialDelayNanoseconds)
        }
        return authResult
    }
}

/// Minimal POSIX loopback listener used to test real non-blocking socket & banner probes deterministically.
private final class EphemeralLoopbackServer: @unchecked Sendable {
    let listenFd: Int32
    let port: Int
    private let lock = NSLock()
    private var stopped = false

    init(handler: @Sendable @escaping (Int32) -> Void) throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw POSIXError(.EIO)
        }
        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        _ = inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)

        let bindRc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRc == 0, Darwin.listen(fd, 8) == 0 else {
            Darwin.close(fd)
            throw POSIXError(.EADDRINUSE)
        }

        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        self.listenFd = fd
        self.port = Int(UInt16(bigEndian: boundAddr.sin_port))

        DispatchQueue.global(qos: .utility).async { [weak self] in
            while true {
                var clientAddr = sockaddr_in()
                var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let clientFd = withUnsafeMutablePointer(to: &clientAddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.accept(fd, $0, &clientLen)
                    }
                }
                if clientFd < 0 {
                    break
                }
                var noSigPipe: Int32 = 1
                _ = setsockopt(clientFd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                handler(clientFd)
                if self == nil { break }
            }
        }
    }

    func stop() {
        lock.lock()
        let alreadyStopped = stopped
        stopped = true
        lock.unlock()
        if !alreadyStopped {
            Darwin.shutdown(listenFd, SHUT_RDWR)
            Darwin.close(listenFd)
        }
    }

    deinit {
        stop()
    }
}
