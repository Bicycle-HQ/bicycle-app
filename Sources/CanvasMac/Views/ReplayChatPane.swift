import SwiftUI

/// No logos or brand marks, only the agent's name. The person's own chat is shown here and sent nowhere.
struct ReplayChatPane: View {
    /// Keyed by the `⟨hl:id⟩` cue id; one lit at a time.
    enum Part: String, CaseIterable, Equatable, Sendable {
        case question = "chat_question"
        case reply = "chat_reply"
    }

    struct Content: Equatable {
        enum Look: Equatable { case terminal, chat }
        let boardID: UUID
        let agent: String
        let look: Look
        let person: String
        let reply: String
        let step: Int
        let total: Int
        var lit: Part?
    }

    let content: Content

    @Environment(\.colorScheme) private var scheme

    static func width(in width: CGFloat) -> CGFloat {
        min(520, max(280, width * 0.36))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Group {
                switch content.look {
                case .terminal: terminal
                case .chat: chat
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(.quaternary, lineWidth: 1))
        .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
        .padding(.top, 74)
        .padding(.bottom, Space.xxxl)
        .padding(.leading, Space.xxl)
        .padding(.trailing, Space.xs)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Your chat in \(content.agent), step \(content.step)")
    }

    private var header: some View {
        HStack(spacing: Space.md) {
            Text(content.agent)
                .font(Typography.label.weight(.semibold))
            Spacer(minLength: Space.md)
            if content.total > 1 {
                Text("Step \(content.step) of \(content.total)")
                    .font(Typography.label)
                    .foregroundStyle(headerDim)
            }
        }
        .foregroundStyle(headerInk)
        .padding(.horizontal, Space.xl)
        .padding(.vertical, Space.md)
        .frame(maxWidth: .infinity)
        .background(headerGround)
    }

    // MARK: - Terminal look

    private static let terminalGround = Color(red: 0.09, green: 0.09, blue: 0.10)
    private static let terminalInk = Color(red: 0.88, green: 0.88, blue: 0.86)
    private static let terminalDim = Color(red: 0.55, green: 0.55, blue: 0.55)
    private static let terminalPrompt = Color(red: 0.16, green: 0.16, blue: 0.18)

    private var terminal: some View {
        ScrollViewReader { proxy in
        ScrollView {
            VStack(alignment: .leading, spacing: Space.xl) {
                HStack(alignment: .firstTextBaseline, spacing: Space.md) {
                    Text(">").foregroundStyle(Self.terminalDim)
                    Text(content.person)
                        .foregroundStyle(Self.terminalInk)
                        .textSelection(.enabled)
                }
                .padding(Space.md)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Self.terminalPrompt, in: RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Self.terminalDim.opacity(0.4), lineWidth: 1))
                .modifier(Lit(on: content.lit == .question, other: content.lit == .reply, radius: 4))
                .id(Part.question)
                HStack(alignment: .firstTextBaseline, spacing: Space.md) {
                    Text("●").foregroundStyle(Self.terminalInk)
                    Text(content.reply.isEmpty ? "(no text reply)" : content.reply)
                        .foregroundStyle(Self.terminalInk)
                        .textSelection(.enabled)
                }
                .modifier(Lit(on: content.lit == .reply, other: content.lit == .question, radius: 4))
                .id(Part.reply)
            }
            .font(.system(size: 12, design: .monospaced))
            .lineSpacing(2)
            .padding(Space.xl)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Self.terminalGround)
        .onChange(of: content.lit) { _, part in scroll(proxy, to: part) }
        }
    }

    private func scroll(_ proxy: ScrollViewProxy, to part: Part?) {
        guard let part else { return }
        withAnimation(.easeInOut(duration: 0.3)) { proxy.scrollTo(part, anchor: .top) }
    }

    // MARK: - Chat look

    private var chat: some View {
        ScrollViewReader { proxy in
        ScrollView {
            VStack(alignment: .leading, spacing: Space.xxl) {
                HStack {
                    Spacer(minLength: Space.xxxl)
                    Text(content.person)
                        .font(.system(size: 13))
                        .foregroundStyle(Glass.ink(scheme))
                        .textSelection(.enabled)
                        .padding(.horizontal, Space.xl)
                        .padding(.vertical, Space.md)
                        .background(Glass.bubble(scheme), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .modifier(Lit(on: content.lit == .question, other: content.lit == .reply, radius: 16))
                }
                .id(Part.question)
                Text(content.reply.isEmpty ? "(no text reply)" : content.reply)
                    .font(.system(size: 13))
                    .lineSpacing(3)
                    .foregroundStyle(Glass.ink(scheme))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .modifier(Lit(on: content.lit == .reply, other: content.lit == .question, radius: 8))
                    .id(Part.reply)
            }
            .padding(Space.xl)
        }
        .background(Glass.island(scheme))
        .onChange(of: content.lit) { _, part in scroll(proxy, to: part) }
        }
    }

    // MARK: - Lit parts

    /// Matches the island's `.cm-show-highlight`.
    private struct Lit: ViewModifier {
        let on: Bool
        let other: Bool
        let radius: CGFloat

        func body(content: _ViewModifier_Content<Self>) -> some View {
            content
                .overlay(RoundedRectangle(cornerRadius: radius + 3, style: .continuous)
                    .fill(Color.accentColor.opacity(0.14))
                    .padding(-3)
                    .opacity(on ? 1 : 0)
                    .allowsHitTesting(false))
                .overlay(RoundedRectangle(cornerRadius: radius + 3, style: .continuous)
                    .stroke(Color.accentColor, lineWidth: 2)
                    .padding(-3)
                    .opacity(on ? 1 : 0))
                .shadow(color: Color.accentColor.opacity(on ? 0.45 : 0), radius: 8)
                .opacity(other ? 0.45 : 1)
                .animation(.easeInOut(duration: 0.25), value: on)
                .animation(.easeInOut(duration: 0.25), value: other)
        }
    }

    // MARK: - Header colours

    private var headerGround: Color {
        content.look == .terminal ? Color(red: 0.14, green: 0.14, blue: 0.15) : Glass.panel(scheme)
    }

    private var headerInk: Color {
        content.look == .terminal ? Self.terminalInk : Glass.ink(scheme)
    }

    private var headerDim: Color {
        content.look == .terminal ? Self.terminalDim : Glass.ink2(scheme)
    }
}
