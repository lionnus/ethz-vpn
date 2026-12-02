import AppKit
import Darwin
import Foundation
import LocalAuthentication
import Network
import Observation
import os
import UserNotifications

enum VPNState {
    case connected(ip: String)
    case connecting
    case disconnected
    case disconnecting

    var isConnected: Bool { if case .connected = self { return true }; return false }
    var isTransitioning: Bool {
        switch self {
        case .connecting, .disconnecting: return true
        default: return false
        }
    }
}

/// Why the last connection attempt or session ended, worded for the user.
struct VPNFailure {
    enum Kind {
        /// Could not establish a session.
        case connectFailed
        /// An established session dropped (network change, sleep, server ended it).
        case connectionLost
    }
    enum Cause {
        case network, credentials, otpSecret, helper, server, other
    }

    let kind: Kind
    let cause: Cause
    let message: String

    var title: String {
        switch kind {
        case .connectFailed:  return "Could not connect to ETHZ VPN"
        case .connectionLost: return "ETHZ VPN connection lost"
        }
    }

    /// Only credential and secret problems are fixed by editing the profile.
    var profileIsAtFault: Bool { cause == .credentials || cause == .otpSecret }
}

enum AppConstants {
    static let appName       = "ETHZ VPN"
    static let defaultRealm  = "student-net"
    static let defaultServer = "sslvpn.ethz.ch"
}

@Observable final class VPNController {
    static let shared = VPNController()

    private(set) var state: VPNState = .disconnected
    private(set) var lastFailure: VPNFailure?
    var lastError: String? { lastFailure?.message }
    private(set) var log: [String] = []
    private(set) var connectedSince: Date?
    var onStateChange: ((VPNState) -> Void)?
    var onError: ((VPNFailure) -> Void)?

    private var statusTimer: Timer?
    private var process: Process?
    private var pendingOutput = Data()
    /// Index into `log` where the established session starts; nil while not yet connected.
    private var sessionLogStart: Int?
    private let pathMonitor = NWPathMonitor()
    /// Whether macOS currently reports any usable network path.
    private var networkAvailable = true
    private static let logger = Logger(subsystem: "com.dcamenisch.ethz-vpn-menubar", category: "vpn")
    private static let connectTimeout: TimeInterval = 60
    private static let connectedMarkers = ["Configured as ", "Connected as ", "ESP session established", "DTLS connected"]

    private init() {
        if isOpenconnectRunning() { state = .connected(ip: vpnIP() ?? ""); connectedSince = Date() }
        pathMonitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async { self?.networkAvailable = path.status == .satisfied }
        }
        pathMonitor.start(queue: .global(qos: .utility))
        startPolling()
    }

    // MARK: - Public API

    func connect(profile: VPNProfile? = nil) {
        guard case .disconnected = state else { return }
        guard let target = profile ?? ProfileStore.shared.activeProfile, !target.username.isEmpty else {
            NotificationCenter.default.post(name: .vpnSecretsNotFound, object: nil)
            return
        }
        ProfileStore.shared.activeProfileID = target.id
        lastFailure = nil
        setState(.connecting)
        SecretVault.authenticate(reason: "connect to the ETH VPN as \(target.username)") { [weak self] result in
            switch result {
            case .success(let context): self?.start(target, context: context)
            case .failure(let error as LAError) where [.userCancel, .appCancel, .systemCancel].contains(error.code):
                self?.setState(.disconnected)
            case .failure(let error): self?.fail(.other, error.localizedDescription)
            }
        }
    }

    private func start(_ target: VPNProfile, context: LAContext) {
        let secrets: (password: String, token: String)?
        do { secrets = try ProfileStore.shared.secrets(for: target, context: context) } catch {
            fail(.other, error.localizedDescription)
            return
        }
        guard let (password, token) = secrets else {
            fail(.credentials, "No password or OTP secret is saved for “\(target.displayName)”. Edit the profile and enter them again.")
            return
        }
        if PrivilegedHelper.isInstalled() {
            launch(target, password: password, token: token)
            return
        }
        PrivilegedHelper.install { [weak self] result in
            switch result {
            case .success: self?.launch(target, password: password, token: token)
            case .failure(let error): self?.fail(.helper, error.localizedDescription)
            }
        }
    }

    func toggleConnection() {
        switch state {
        case .disconnected: connect()
        case .connected:    disconnect()
        default: break
        }
    }

    func disconnect() {
        guard process != nil || isOpenconnectRunning() else { return }
        setState(.disconnecting)
        process = nil
        stopHelper { [weak self] in
            if case .disconnecting = self?.state { self?.setState(.disconnected) }
        }
    }

    // MARK: - Connection

    private func launch(_ profile: VPNProfile, password: String, token: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        proc.arguments = ["-n", PrivilegedHelper.helperPath, "connect", profile.username, profile.realm, profile.server]

        let stdin = Pipe(), output = Pipe()
        proc.standardInput = stdin
        proc.standardOutput = output
        proc.standardError = output
        log = ["Connecting [\(profile.displayName)] \(profile.username)@\(profile.realm).ethz.ch to \(profile.server)"]
        pendingOutput = Data()
        sessionLogStart = nil

        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            DispatchQueue.main.async { self?.consume(data, from: proc) }
        }
        proc.terminationHandler = { [weak self] proc in
            output.fileHandleForReading.readabilityHandler = nil
            let rest = output.fileHandleForReading.readDataToEndOfFile()
            DispatchQueue.main.async {
                self?.consume(rest, from: proc)
                self?.processExited(proc, server: profile.server)
            }
        }

        do {
            try proc.run()
        } catch {
            fail(.helper, "Could not start the VPN helper: \(error.localizedDescription)")
            return
        }
        process = proc
        stdin.fileHandleForWriting.write(Data("\(password)\n\(token)\n".utf8))
        try? stdin.fileHandleForWriting.close()

        DispatchQueue.main.asyncAfter(deadline: .now() + Self.connectTimeout) { [weak self] in
            guard let self, self.process === proc, case .connecting = self.state else { return }
            self.process = nil
            self.stopHelper {}
            if self.networkAvailable {
                self.fail(.network, "Timed out after \(Int(Self.connectTimeout)) seconds without a connection to \(profile.server). The network may be slow or blocking VPN traffic.")
            } else {
                self.fail(.network, "No internet connection. Connect to a network and try again.")
            }
        }
    }

    private func consume(_ data: Data, from proc: Process) {
        guard process === proc, !data.isEmpty else { return }
        pendingOutput.append(data)
        while let newline = pendingOutput.firstIndex(of: 0x0A) {
            let line = String(decoding: pendingOutput[..<newline], as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            pendingOutput.removeSubrange(...newline)
            guard !line.isEmpty else { continue }
            log.append(line)
            Self.logger.info("\(line, privacy: .public)")
            if log.count > 300 {
                let drop = log.count - 300
                log.removeFirst(drop)
                sessionLogStart = sessionLogStart.map { max(0, $0 - drop) }
            }
            if case .connecting = state, Self.connectedMarkers.contains(where: line.contains) {
                sessionLogStart = log.count - 1
                setState(.connected(ip: vpnIP() ?? ""))
            }
        }
    }

    private func processExited(_ proc: Process, server: String) {
        guard process === proc else { return }
        process = nil
        if let tail = String(data: pendingOutput, encoding: .utf8), !tail.isEmpty { log.append(tail) }
        let wasConnecting = { if case .connecting = state { return true }; return false }()
        if wasConnecting {
            report(ConnectionDiagnosis.connectFailure(status: proc.terminationStatus, log: log,
                                                      server: server, networkAvailable: networkAvailable))
        } else if case .connected = state, proc.terminationStatus != 0 {
            let session = Array(log[(sessionLogStart ?? 0)...])
            report(ConnectionDiagnosis.sessionLost(status: proc.terminationStatus, log: session,
                                                   server: server, networkAvailable: networkAvailable))
        } else {
            setState(.disconnected)
            postNotification(body: "VPN connection closed.")
        }
    }

    private func fail(_ cause: VPNFailure.Cause, _ message: String) {
        report(VPNFailure(kind: .connectFailed, cause: cause, message: message))
    }

    private func report(_ failure: VPNFailure) {
        lastFailure = failure
        sessionLogStart = nil
        log.append("Error: \(failure.message)")
        Self.logger.error("\(failure.message, privacy: .public)")
        setState(.disconnected)
        postNotification(title: failure.title, body: failure.message)
        onError?(failure)
    }

    private func stopHelper(completion: @escaping () -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            PrivilegedHelper.run("/usr/bin/sudo", ["-n", PrivilegedHelper.helperPath, "disconnect"])
            DispatchQueue.main.async(execute: completion)
        }
    }

    // MARK: - Status polling (also picks up sessions started from the CLI)

    private func startPolling() {
        statusTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            self?.pollStatus()
        }
    }

    private func pollStatus() {
        let running = isOpenconnectRunning()
        switch state {
        case .connecting:
            break
        case .disconnecting:
            if !running { setState(.disconnected) }
        case .connected:
            if running {
                setState(.connected(ip: vpnIP() ?? ""))
            } else if process == nil {
                // Session started elsewhere (e.g. the CLI); we have no output to diagnose.
                report(VPNFailure(kind: .connectionLost, cause: networkAvailable ? .other : .network,
                                  message: networkAvailable
                                      ? "The VPN session ended unexpectedly. Reconnect to start a new one."
                                      : "The network went away and the VPN session ended. Reconnect once you are back online."))
            }
        case .disconnected:
            if running { setState(.connected(ip: vpnIP() ?? "")) }
        }
    }

    // MARK: - Helpers

    private func setState(_ newState: VPNState) {
        if !newState.isConnected { connectedSince = nil }
        else if !state.isConnected { connectedSince = Date() }
        state = newState
        onStateChange?(newState)
    }

    func isOpenconnectRunning() -> Bool {
        PrivilegedHelper.run("/usr/bin/pgrep", ["-x", "openconnect"]).status == 0
    }

    func vpnIP() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0 else { return nil }
        defer { freeifaddrs(ifaddr) }
        var cursor = ifaddr
        while let ifa = cursor {
            defer { cursor = ifa.pointee.ifa_next }
            guard String(cString: ifa.pointee.ifa_name).hasPrefix("utun"),
                  let addr = ifa.pointee.ifa_addr, addr.pointee.sa_family == AF_INET else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: host)
                if !ip.isEmpty { return ip }
            }
        }
        return nil
    }

    private func postNotification(title: String = AppConstants.appName, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}

/// Turns openconnect/helper output into an actionable message.
///
/// Patterns are matched per line, and network problems are checked before
/// credential ones, so a flaky connection is never reported as a bad profile.
enum ConnectionDiagnosis {
    private static func matcher(_ log: [String]) -> (_ needles: [String], _ also: [String]) -> Bool {
        let lines = log.map { $0.lowercased() }
        return { needles, also in
            lines.contains { line in
                needles.contains(where: line.contains) && (also.isEmpty || also.contains(where: line.contains))
            }
        }
    }

    private static let networkNeedles = [
        "getaddrinfo", "failed to resolve", "nodename nor servname", "failed to connect to",
        "connection refused", "network is unreachable", "network is down", "failed to open https connection",
        "no route to host", "timed out", "connection reset", "broken pipe", "host is down",
        "ssl connection failure", "failed to read from ssl socket", "failed to write to ssl socket",
        "dead peer", "reconnect failed", "server closed connection", "unexpected eof",
    ]

    /// The connect attempt never produced a working session.
    static func connectFailure(status: Int32, log: [String], server: String, networkAvailable: Bool) -> VPNFailure {
        let has = matcher(log)
        func failure(_ cause: VPNFailure.Cause, _ message: String) -> VPNFailure {
            VPNFailure(kind: .connectFailed, cause: cause, message: message)
        }

        if has(["a password is required", "a terminal is required"], []) {
            return failure(.helper, "The VPN helper is not authorized. Open Manage Profiles and save a profile to reinstall it.")
        }
        if let helperLine = log.last(where: { $0.hasPrefix("ethz-vpn-helper:") }) {
            let text = String(helperLine.dropFirst("ethz-vpn-helper:".count)).trimmingCharacters(in: .whitespaces).capitalizedFirst
            let lower = text.lowercased()
            let cause: VPNFailure.Cause = lower.contains("otp secret") ? .otpSecret
                : (lower.contains("password") || lower.contains("username") || lower.contains("realm")) ? .credentials
                : .helper
            return failure(cause, text)
        }
        if !networkAvailable {
            return failure(.network, "No internet connection. Connect to a network and try again.")
        }
        if has(["getaddrinfo", "failed to resolve", "nodename nor servname"], []) {
            return failure(.network, "Could not resolve \(server). Check your internet connection and the server name.")
        }
        if has(["certificate"], ["verify", "invalid", "fail"]) {
            return failure(.server, "The server certificate for \(server) could not be verified. If you are on a hotel or captive-portal network, sign in to it first.")
        }
        // openconnect's own messages for a secret it cannot turn into a code.
        if has(["invalid software token seed", "failed to generate otp tokencode", "token secret"], ["invalid", "fail", "unable"]) {
            return failure(.otpSecret, "The saved OTP secret is not usable for generating codes. Re-enter it in the profile.")
        }
        // A dropped request during login also ends in "failed to obtain webvpn cookie",
        // so a network error anywhere in the attempt wins over a credentials verdict.
        if has(networkNeedles, []) {
            return failure(.network, "Could not reach \(server). The network may be unstable; check your connection and try again.")
        }
        if has(["login failed", "failed to obtain webvpn cookie", "authentication failed", "auth failed", "invalid credentials"], []) {
            return failure(.credentials, "Login failed. ETH rejected the username, WLAN password or OTP code. Check the profile, the realm, and that your Mac's clock is correct.")
        }
        if has(["vpnc-script", "failed to spawn script"], []) || has(["script"], ["returned error"]) {
            return failure(.helper, "Connected, but configuring the network failed (vpnc-script). Reinstall the helper from Manage Profiles.")
        }
        let last = log.last(where: { !$0.hasPrefix("Connecting [") }) ?? "no output"
        return failure(.other, "openconnect exited with status \(status): \(last)")
    }

    /// An established session ended. The profile worked, so never blame it.
    static func sessionLost(status: Int32, log: [String], server: String, networkAvailable: Bool) -> VPNFailure {
        let has = matcher(log)
        func lost(_ cause: VPNFailure.Cause, _ message: String) -> VPNFailure {
            VPNFailure(kind: .connectionLost, cause: cause, message: message)
        }

        if !networkAvailable {
            return lost(.network, "The network went away and the VPN session ended. Reconnect once you are back online.")
        }
        if has(["cookie", "session"], ["rejected", "expired", "terminated", "no longer valid", "idle timeout"]) {
            return lost(.server, "ETH ended the VPN session (it expired or was closed by the server). Reconnect to start a new one.")
        }
        if has(networkNeedles, []) || has(["login failed", "failed to obtain webvpn cookie", "authentication failed"], []) {
            // A re-login after a long outage can also fail; that is still a network drop, not a bad profile.
            return lost(.network, "The connection to \(server) dropped, most likely because the network was interrupted. Reconnect once your connection is stable.")
        }
        return lost(.other, "The VPN session ended unexpectedly (openconnect exited with status \(status)). Reconnect to start a new one.")
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

extension Notification.Name {
    static let vpnSecretsNotFound = Notification.Name("com.dcamenisch.ethz-vpn.secretsNotFound")
}
