import Base
import Foundation
import Observation

/// Serves Bicycle's loopback remote host on the tailnet through the `tailscale` CLI, and owns whether it is reachable.
/// Raw CLI output is never logged: it carries tailnet names and addresses.
@MainActor
@Observable
public final class TailscaleExposure {
    public enum State: Equatable, Sendable {
        case off, notInstalled, notRunning, notLoggedIn, httpsDisabled, starting
        case reachable(URL)
        case failed(String)
    }

    public struct Peer: Equatable, Sendable {
        public enum Path: String, Sendable { case direct, relayed }
        public let name: String
        public let path: Path
    }

    /// What `tailscale status --json` says, cut to what Bicycle needs.
    struct Status: Equatable {
        var state: State
        var dnsName: String?
        var peers: [Peer]
    }

    public private(set) var state: State = .off
    public private(set) var peers: [Peer] = []

    /// Called once a probe confirms the URL, and with nil when serving stops.
    @ObservationIgnored public var onReachable: (@MainActor (URL?) async -> Void)?

    @ObservationIgnored private var port: Int?
    @ObservationIgnored private var environmentID = ""
    @ObservationIgnored private var runID = ""
    @ObservationIgnored private var servedHTTPSPort: Int?
    @ObservationIgnored private var work: Task<Void, Never>?

    static let candidates = ["/Applications/Tailscale.app/Contents/MacOS/Tailscale",
                             "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale", "/usr/bin/tailscale"]
    nonisolated static let timeout: TimeInterval = 3.5

    public init() {}

    // MARK: - Turning on and off

    public func turnOn(port: Int, environmentID: String, runID: String) {
        // A new host port needs a new serve.
        if port != self.port { servedHTTPSPort = nil }
        self.port = port
        self.environmentID = environmentID
        self.runID = runID
        run { await $0.bringUp() }
    }

    public func turnOff() {
        port = nil
        run { await $0.tearDown() }
    }

    /// At app focus and wake. Does nothing while off.
    public func recheck() {
        guard port != nil, work == nil else { return }
        run { await $0.bringUp() }
    }

    /// Blocking, for app quit: stops serving so the tailnet name stops answering.
    public func stopServingNow() {
        guard let https = servedHTTPSPort, let cli = Self.cli() else { return }
        _ = try? Self.cliRun(cli, ["serve", "--https=\(https)", "off"])
        servedHTTPSPort = nil
    }

    private func run(_ body: @escaping @MainActor (TailscaleExposure) async -> Void) {
        work?.cancel()
        work = Task { [weak self] in
            guard let self else { return }
            await body(self)
            if !Task.isCancelled { self.work = nil }
        }
    }

    private func set(_ new: State) {
        guard new != state else { return }
        state = new
        Trace.line("remote access: tailscale \(Self.label(new))")
    }

    private func bringUp() async {
        guard let port else { return }
        guard let cli = Self.cli() else { return set(.notInstalled) }
        if case .reachable = state {} else { set(.starting) }
        guard let status = await Self.status(cli) else { return set(.failed("Tailscale didn't answer")) }
        peers = status.peers
        guard status.state == .starting, let dnsName = status.dnsName else { return set(status.state) }

        let https: Int
        if let served = servedHTTPSPort {
            https = served
        } else {
            let serveStatus = await Self.background { try? Self.cliRun(cli, ["serve", "status", "--json"]) }
            guard let choice = await Self.httpsPort(serveStatus.flatMap { $0.status == 0 ? $0.stdout : nil },
                                                    environmentID: environmentID) else {
                return set(.failed("Tailscale already serves something else on 443 and 8443"))
            }
            https = choice.port
            if choice.replace {
                Trace.line("remote access: replacing an earlier Bicycle serve on \(https)")
                _ = await Self.background { try? Self.cliRun(cli, ["serve", "--https=\(https)", "off"]) }
            }
            let out = await Self.background {
                try? Self.cliRun(cli, ["serve", "--bg", "--https=\(https)", "http://127.0.0.1:\(port)"])
            }
            guard out?.status == 0 else { return set(.failed("Tailscale couldn't start serving")) }
            servedHTTPSPort = https
        }
        guard !Task.isCancelled, self.port != nil else { return }

        let url = URL(string: https == 443 ? "https://\(dnsName)" : "https://\(dnsName):\(https)")!
        // The first certificate can take a few seconds.
        for attempt in 0..<6 {
            if await Self.probe(url, environmentID: environmentID, runID: runID) {
                if state != .reachable(url) {
                    set(.reachable(url))
                    await onReachable?(url)
                }
                return
            }
            guard !Task.isCancelled, attempt < 5 else { break }
            try? await Task.sleep(for: .seconds(2))
        }
        if !Task.isCancelled { set(.failed("Bicycle didn't answer at its tailnet address")) }
    }

    private func tearDown() async {
        if let https = servedHTTPSPort, let cli = Self.cli() {
            _ = await Self.background { try? Self.cliRun(cli, ["serve", "--https=\(https)", "off"]) }
        }
        servedHTTPSPort = nil
        peers = []
        set(.off)
        await onReachable?(nil)
    }

    // MARK: - CLI

    static func cli() -> String? {
        candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public static var isInstalled: Bool { cli() != nil }

    nonisolated static func cliRun(_ cli: String, _ args: [String]) throws -> ProcessRunner.Output {
        try ProcessRunner.run(binary: cli, args: args, idleTimeout: timeout, readerGrace: 0.5, label: "tailscale")
    }

    nonisolated static func background<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await Task.detached(operation: body).value
    }

    static func status(_ cli: String) async -> Status? {
        let out = await background { try? cliRun(cli, ["status", "--json"]) }
        guard let out else { return nil }
        // A stopped backend still prints JSON, sometimes with a non-zero exit.
        return parseStatus(out.stdout)
    }

    /// `.starting` means ready to serve: running, logged in, HTTPS allowed.
    nonisolated static func parseStatus(_ data: Data) -> Status? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let backend = root["BackendState"] as? String ?? ""
        let me = root["Self"] as? [String: Any] ?? [:]
        let dnsName = (me["DNSName"] as? String).map { $0.hasSuffix(".") ? String($0.dropLast()) : $0 }
        let peerMap = root["Peer"] as? [String: [String: Any]] ?? [:]
        let peers = peerMap.values.compactMap { peer -> Peer? in
            guard peer["Online"] as? Bool ?? false else { return nil }
            let name = (peer["HostName"] as? String) ?? (peer["DNSName"] as? String) ?? "peer"
            let direct = !((peer["CurAddr"] as? String) ?? "").isEmpty
            return Peer(name: name, path: direct ? .direct : .relayed)
        }.sorted { $0.name < $1.name }

        let state: State
        switch backend {
        case "Running":
            let capMap = me["CapMap"] as? [String: Any] ?? [:]
            let caps = me["Capabilities"] as? [String] ?? []
            let https = capMap["https"] != nil || caps.contains("https")
            state = !https ? .httpsDisabled : (dnsName?.isEmpty ?? true) ? .failed("MagicDNS is off") : .starting
        case "NeedsLogin", "NeedsMachineAuth":
            state = .notLoggedIn
        default:
            state = .notRunning
        }
        return Status(state: state, dnsName: dnsName, peers: peers)
    }

    /// 443, else 8443: a free port, or one whose handlers are all Bicycle's (`replace`). nil when both are someone else's.
    static func httpsPort(_ serveStatus: Data?, environmentID: String) async -> (port: Int, replace: Bool)? {
        let root = serveStatus.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let web = root?["Web"] as? [String: Any] ?? [:]
        ports: for port in [443, 8443] {
            let handlers = web.filter { $0.key.hasSuffix(":\(port)") }.values
                .flatMap { (($0 as? [String: Any])?["Handlers"] as? [String: Any] ?? [:]).values }
            if handlers.isEmpty { return (port, false) }
            for handler in handlers {
                guard let proxy = (handler as? [String: Any])?["Proxy"] as? String,
                      proxy.hasPrefix("http://127.0.0.1:"), let url = URL(string: proxy),
                      await isBicycleOrDead(url, environmentID: environmentID) else { continue ports }
            }
            return (port, true)
        }
        return nil
    }

    /// A loopback target is Bicycle's when it answers with this Mac's environment, or answers nothing (an earlier run).
    static func isBicycleOrDead(_ base: URL, environmentID: String) async -> Bool {
        var request = URLRequest(url: base.appendingPathComponent(".well-known/bicycle/environment"))
        request.timeoutInterval = 2
        request.setValue("https://app.usebicycle.app", forHTTPHeaderField: "Origin")
        guard let (data, _) = try? await URLSession.shared.data(for: request) else { return true }
        let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        return body?["environmentId"] as? String == environmentID
    }

    /// Reachable means this run's host answers, not a stale serve of an earlier run.
    static func probe(_ base: URL, environmentID: String, runID: String) async -> Bool {
        var request = URLRequest(url: base.appendingPathComponent(".well-known/bicycle/environment"))
        request.timeoutInterval = 5
        request.setValue("https://app.usebicycle.app", forHTTPHeaderField: "Origin")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return body["environmentId"] as? String == environmentID && body["runId"] as? String == runID
    }

    static func label(_ state: State) -> String {
        switch state {
        case .off: "off"
        case .notInstalled: "not installed"
        case .notRunning: "not running"
        case .notLoggedIn: "not logged in"
        case .httpsDisabled: "https disabled"
        case .starting: "starting"
        case .reachable: "reachable"
        case let .failed(reason): "failed: \(reason)"
        }
    }
}
