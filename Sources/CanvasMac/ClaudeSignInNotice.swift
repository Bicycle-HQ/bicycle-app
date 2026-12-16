import Base
import Runtime
import SwiftUI

/// An expired `claude` sign-in fails every board run; the bar offers `claude auth login` until `claude auth status` says signed in.
@MainActor
@Observable
final class ClaudeSignInNotice {
    static let shared = ClaudeSignInNotice()

    private(set) var needed = false
    private(set) var signIn: AgentProbe.SignIn?
    private(set) var waiting = false
    @ObservationIgnored private var pollTask: Task<Void, Never>?

    private init() {}

    func markNeeded() {
        needed = true
        signIn = .signedOut
    }

    func startSignIn() {
        AgentProbe.openClaudeLogin()
        pollTask?.cancel()
        waiting = true
        pollTask = Task { [weak self] in
            for _ in 0..<100 {
                try? await Task.sleep(for: .seconds(3))
                if Task.isCancelled { return }
                guard let self else { return }
                if await self.refresh() == .signedIn { break }
            }
            self?.waiting = false
        }
    }

    @discardableResult
    func refresh() async -> AgentProbe.SignIn {
        let answer = await Task.detached(priority: .utility) { () -> AgentProbe.SignIn in
            guard let binary = AgentProbe.executable(.claude) else { return .unknown }
            return AgentProbe.signIn(.claude, binary: binary)
        }.value
        signIn = answer
        if answer == .signedIn {
            if needed { Trace.line("claude sign-in: signed in again") }
            needed = false
            waiting = false
        }
        return answer
    }
}

struct ClaudeSignInBar: View {
    @Environment(\.colorScheme) private var scheme
    private var notice: ClaudeSignInNotice { .shared }

    var body: some View {
        if notice.needed {
            HStack(spacing: Space.md) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(Palette.warning)
                Text(notice.waiting
                     ? "Finish signing in to Claude Code in Terminal and your browser…"
                     : "Claude Code is signed out, so board runs stop. Sign in to keep going.")
                    .font(.system(size: 12, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                if notice.waiting {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Sign in to Claude") { notice.startSignIn() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
            }
            .foregroundStyle(Glass.ink2(scheme))
            .padding(.horizontal, Space.lg)
            .padding(.vertical, Space.md)
            .frame(maxWidth: 560)
            .glassPanel(RoundedRectangle(cornerRadius: 12))
            // Below the window's top row, the clearance the replay and tour panes use.
            .padding(.top, 74)
            .padding(.horizontal, Space.lg)
            .accessibilityIdentifier("claude-sign-in-bar")
        }
    }
}

/// Separate from "Claude account", which is Bicycle's own token.
struct ClaudeCodeSignInSection: View {
    private var notice: ClaudeSignInNotice { .shared }

    var body: some View {
        SettingsSection(
            title: "Claude Code",
            subtitle: "Board runs use the Claude Code app on this Mac and its own sign-in."
        ) {
            HStack(spacing: Space.lg) {
                switch notice.signIn {
                case .signedIn?:
                    Label("Signed in", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(Palette.success)
                case .signedOut?:
                    Label("Needs signing in", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(Palette.warning)
                case .unknown?:
                    Label("Could not check (is Claude Code installed?)", systemImage: "questionmark.circle")
                case nil:
                    ProgressView().controlSize(.small)
                }
                Spacer()
                if notice.waiting {
                    ProgressView().controlSize(.small)
                } else if notice.signIn == .signedOut {
                    Button("Sign in to Claude") { notice.startSignIn() }
                        .buttonStyle(.borderedProminent)
                } else if notice.signIn == .signedIn {
                    Button("Sign in again") { notice.startSignIn() }
                }
            }
        }
        .task { await notice.refresh() }
    }
}
