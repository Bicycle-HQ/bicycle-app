import AppKit
import Base
import Runtime
import SwiftUI

/// Its own window so it opens from Settings, a refused request or an email link, whichever window is in front.
@MainActor
final class BicycleSignInPanel: NSObject, NSWindowDelegate {
    static let shared = BicycleSignInPanel()

    private var window: NSWindow?
    private let model = BicycleSignInModel()

    /// Opened with no move, the window keeps whatever move it is showing.
    func show(move: BicycleMove? = nil, error: String? = nil) {
        if let error {
            model.error = error
            model.note = nil
        }
        if let move { model.move = model.move.map { $0.merging(move) } ?? move }
        if window == nil {
            let hosting = NSHostingController(rootView: BicycleSignInView(model: model))
            let window = NSWindow(contentViewController: hosting)
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            self.window = window
        }
        updateTitle()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func dropMove(_ parts: Set<BicycleMove.Part>) {
        guard let move = model.move else { return }
        let left = move.removing(parts)
        model.move = left.isEmpty ? nil : left
        updateTitle()
    }

    private func updateTitle() {
        window?.title = model.move?.isEmpty == false ? "Move to Bicycle Cloud" : "Sign in to Bicycle Cloud"
    }

    func close() {
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        BicycleAccount.shared.signInSheetClosed()
        model.reset()
    }
}

@MainActor
@Observable
final class BicycleSignInModel {
    enum Step { case email, code }

    var step: Step = .email
    var email = ""
    var code = ""
    var error: String?
    var busy = false
    var note: String?
    var move: BicycleMove?

    /// The move stays: the waiting actions still apply on sign-in.
    func useAnotherEmail() {
        step = .email
        code = ""
        error = nil
        note = nil
        busy = false
    }

    func reset() {
        move = nil
        useAnotherEmail()
    }

    var emailIsPlausible: Bool {
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.contains("@") && trimmed.contains(".") && !trimmed.contains(" ")
    }

    var codeIsComplete: Bool {
        code.trimmingCharacters(in: .whitespacesAndNewlines).count == 6
    }

    /// Returns once the browser opens; sign-in finishes when the redirect reaches the app.
    func google() {
        note = nil
        run {
            try await BicycleAccount.shared.signInWithGoogle()
            self.note = "Finish signing in in your browser."
        }
    }

    func sendCode() {
        let address = email.trimmingCharacters(in: .whitespacesAndNewlines)
        run {
            try await BicycleAccount.shared.sendEmailCode(to: address)
            self.step = .code
        }
    }

    func verify() {
        let address = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let typed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        run { try await BicycleAccount.shared.verifyEmailCode(email: address, code: typed) }
    }

    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        busy = true
        error = nil
        Task { @MainActor in
            do {
                try await work()
            } catch {
                self.error = error.localizedDescription
                self.note = nil
            }
            self.busy = false
        }
    }
}

struct BicycleSignInView: View {
    @Bindable var model: BicycleSignInModel

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxl) {
            if let move = model.move, !move.isEmpty {
                VStack(alignment: .leading, spacing: Space.md) {
                    Text(move.heading).font(Typography.title)
                    BicycleMoveSummary(move: move)
                }
            } else {
                VStack(alignment: .leading, spacing: Space.xs) {
                    Text("Sign in to Bicycle Cloud").font(Typography.title)
                    Consequence("Bicycle Cloud routes need an account. Everything on this Mac works without one.")
                }
            }

            Button {
                model.google()
            } label: {
                Text("Continue with Google").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(model.busy)

            if let note = model.note {
                Text(note)
                    .font(Typography.label)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: Space.md) {
                Rectangle().fill(.quaternary).frame(height: 1)
                Text("or").font(Typography.label).foregroundStyle(.secondary)
                Rectangle().fill(.quaternary).frame(height: 1)
            }

            SettingItem(label: "Email") {
                switch model.step {
                case .email:
                    HStack(spacing: Space.md) {
                        TextField("you@example.com", text: $model.email)
                            .textFieldStyle(.roundedBorder)
                            .textContentType(.emailAddress)
                            .onSubmit { if model.emailIsPlausible { model.sendCode() } }
                        Button("Send code") { model.sendCode() }
                            .disabled(model.busy || !model.emailIsPlausible)
                    }
                    Consequence("Bicycle emails you a 6-digit code. The link in the email signs you in too.")
                case .code:
                    HStack(spacing: Space.md) {
                        TextField("6-digit code", text: $model.code)
                            .textFieldStyle(.roundedBorder)
                            .textContentType(.oneTimeCode)
                            .font(Typography.body.monospacedDigit())
                            .frame(maxWidth: 160)
                            .onSubmit { if model.codeIsComplete { model.verify() } }
                        Button("Verify") { model.verify() }
                            .disabled(model.busy || !model.codeIsComplete)
                        Spacer()
                        Button("Use another email") { model.useAnotherEmail() }
                            .buttonStyle(.link)
                    }
                    Consequence("Sent to \(model.email.trimmingCharacters(in: .whitespacesAndNewlines)).")
                }
            }

            if let error = model.error {
                Text(error)
                    .font(Typography.body)
                    .foregroundStyle(Palette.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            if let move = model.move, !move.isEmpty {
                Text(move.ifClosed)
                    .font(Typography.label)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            LegalAgreementLine()
                .font(Typography.label)
                .foregroundStyle(.secondary)
        }
        .padding(Space.xxxl)
        .frame(width: 400)
    }
}

struct LegalAgreementLine: View {
    static let termsURL = "https://usebicycle.app/terms"
    static let privacyURL = "https://usebicycle.app/privacy"

    private static let markdown: String =
        "By continuing, you agree to the [Terms](\(termsURL)) and [Privacy Policy](\(privacyURL))."

    var body: some View {
        Text((try? AttributedString(markdown: Self.markdown))
             ?? AttributedString("By continuing, you agree to the Terms and Privacy Policy."))
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct BicycleAccountSection: View {
    @State private var account = BicycleAccount.shared
    @State private var signingOut = false

    var body: some View {
        SettingsSection(
            title: "Bicycle Cloud account",
            subtitle: "Needed only for Bicycle Cloud routes. Everything on this Mac works signed out."
        ) {
            if let email = account.email ?? (account.isSignedIn ? "your account" : nil) {
                HStack(spacing: Space.lg) {
                    Label("Signed in as \(email)", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(Palette.success)
                    Spacer()
                    Button("Sign out") {
                        signingOut = true
                        Task {
                            await account.signOut()
                            signingOut = false
                        }
                    }
                    .disabled(signingOut)
                }
            } else {
                HStack(spacing: Space.lg) {
                    Text("Not signed in").font(Typography.body).foregroundStyle(.secondary)
                    Spacer()
                    Button("Sign in") { BicycleSignInPanel.shared.show() }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
    }
}
