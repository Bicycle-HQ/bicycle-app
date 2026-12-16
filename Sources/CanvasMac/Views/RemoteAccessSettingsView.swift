import Runtime
import SwiftUI

struct RemoteAccessSettingsView: View {
    @State private var access = RemoteAccess.shared

    var body: some View {
        SettingsPageScroll(page: .remoteAccess) {
            SettingsSection(
                title: "Remote access",
                subtitle: "Open app.usebicycle.app on a device signed in to the same Bicycle and Tailscale accounts."
            ) {
                SettingItem(label: "Remote access", anchor: "remoteAccess") {
                    if let blocker { blocker } else {
                        Toggle("Control this Mac's boards from the web",
                               isOn: Binding(get: { access.enabled }, set: { access.setEnabled($0) }))
                        if access.enabled { status }
                    }
                }
            }
            .id("remoteAccess")
        }
    }

    /// What stops remote access from working; shown instead of the switch. Fixing it outside the app brings the switch back.
    private var blocker: AnyView? {
        if !access.signedIn { return AnyView(Consequence("Sign in to Bicycle first", warns: true)) }
        if !TailscaleExposure.isInstalled { return AnyView(installLink) }
        switch access.exposure.state {
        case .notInstalled: return AnyView(installLink)
        case .notRunning, .notLoggedIn: return AnyView(signInTailscale)
        case .httpsDisabled: return AnyView(httpsLink)
        default: return nil
        }
    }

    private var installLink: some View {
        Link("Install Tailscale to use this", destination: URL(string: "https://tailscale.com/download/mac")!)
    }

    private var signInTailscale: some View {
        Consequence("Open Tailscale and sign in. The first time, macOS may ask to let Bicycle use it.", warns: true)
    }

    private var httpsLink: some View {
        Link("Turn on HTTPS certificates in your Tailscale admin DNS page",
             destination: URL(string: "https://login.tailscale.com/admin/dns")!)
    }

    @ViewBuilder
    private var status: some View {
        if let problem = access.hostProblem {
            Consequence(problem, warns: true)
        } else {
            switch access.exposure.state {
            case .off, .starting:
                Consequence("Starting…")
            case let .reachable(url):
                Consequence("Reachable at \(url.absoluteString)")
                ForEach(access.exposure.peers, id: \.name) { peer in
                    Consequence("\(peer.name): \(peer.path == .direct ? "direct" : "relayed")")
                }
            case .notInstalled, .notRunning, .notLoggedIn, .httpsDisabled:
                EmptyView()
            case let .failed(reason):
                Consequence(reason, warns: true)
            }
        }
    }
}
