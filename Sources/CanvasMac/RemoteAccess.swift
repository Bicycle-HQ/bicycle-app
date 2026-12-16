import AppKit
import Base
import Foundation
import Observation
import Runtime

/// The "Remote access" setting: serves the loopback remote host on the tailnet and registers its URL with `/v1/devices`.
@MainActor
@Observable
final class RemoteAccess {
    static let shared = RemoteAccess()

    let exposure = TailscaleExposure()
    private(set) var enabled = AppSettings.remoteAccessOn

    /// Why the loopback host could not start, shown under the toggle.
    private(set) var hostProblem: String?
    @ObservationIgnored private weak var model: AppModel?
    /// One start at a time: launch and the first focus both ask.
    @ObservationIgnored private var applying = false
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var registered: String?

    private init() {
        exposure.onReachable = { [weak self] url in await self?.register(url) }
    }

    func start(model: AppModel) {
        guard observers.isEmpty else { return }
        self.model = model
        let center = NotificationCenter.default
        let workspace = NSWorkspace.shared.notificationCenter
        observers = [
            center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { RemoteAccess.shared.refresh() }
            },
            workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { RemoteAccess.shared.refresh() }
            },
            center.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    RemoteAccess.shared.exposure.stopServingNow()
                    RemoteAccess.shared.model?.stopRemoteHost()
                }
            },
        ]
        if enabled { apply() }
    }

    var signedIn: Bool { BicycleAccount.shared.isSignedIn }

    func setEnabled(_ on: Bool) {
        enabled = on
        AppSettings.setRemoteAccessOn(on)
        apply()
    }

    /// At focus and wake: picks up a sign-in made since, and re-reads Tailscale.
    func refresh() {
        if enabled, signedIn, exposure.state == .off { apply() } else { exposure.recheck() }
    }

    /// The one on/off path: the loopback host and its tailnet exposure start and stop together.
    private func apply() {
        guard enabled, signedIn, let model else { return turnOff() }
        guard !applying else { return }
        applying = true
        Task {
            defer { applying = false }
            do {
                let host = try await model.startRemoteHost()
                guard enabled, signedIn else { return turnOff() }
                hostProblem = nil
                exposure.turnOn(port: host.port, environmentID: host.environmentID, runID: host.runID)
            } catch {
                hostProblem = "The remote host could not start: \(error.localizedDescription)"
                exposure.turnOff()
            }
        }
    }

    private func turnOff() {
        exposure.turnOff()
        model?.stopRemoteHost()
        hostProblem = nil
    }

    private func register(_ url: URL?) async {
        guard let token = await BicycleAccount.shared.accessToken() else { return }
        let id = RemoteHost.environmentID
        var request: URLRequest
        if let url {
            request = URLRequest(url: URL(string: "\(BicycleGateway.baseURL)/v1/devices/mac")!)
            request.httpMethod = "PUT"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: [
                "environmentId": id, "deviceName": Host.current().localizedName ?? "Mac", "url": url.absoluteString,
            ])
        } else {
            guard registered != nil else { return }
            request = URLRequest(url: URL(string: "\(BicycleGateway.baseURL)/v1/devices/mac/\(id)")!)
            request.httpMethod = "DELETE"
        }
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let status = ((try? await URLSession.shared.data(for: request))?.1 as? HTTPURLResponse)?.statusCode
        if status == 204 { registered = url == nil ? nil : id }
        Trace.line("remote access: \(url == nil ? "unregister" : "register") HTTP \(status.map(String.init) ?? "failed")")
    }
}
