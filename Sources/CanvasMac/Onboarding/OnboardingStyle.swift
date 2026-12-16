import SwiftUI

// Every colour comes from the card palette the sky picked.

private struct CardPaletteKey: EnvironmentKey {
    static let defaultValue = CardPalette.light
}

extension EnvironmentValues {
    var cardPalette: CardPalette {
        get { self[CardPaletteKey.self] }
        set { self[CardPaletteKey.self] = newValue }
    }
}

enum RideFont {
    static func serif(_ size: CGFloat) -> Font { .custom("Iowan Old Style", size: size).weight(.semibold) }
    static func sans(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font { .system(size: size, weight: weight) }
    static func mono(_ size: CGFloat) -> Font { .system(size: size, design: .monospaced) }
}

struct RideButtonStyle: ButtonStyle {
    enum Kind { case plain, primary, ghost }

    var kind: Kind = .plain
    var small = false
    @Environment(\.cardPalette) private var palette
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let background: Color = switch kind {
        case .plain: palette.row
        case .primary: palette.blue
        case .ghost: .clear
        }
        let border: Color = switch kind {
        case .plain: palette.line
        case .primary: palette.blue
        case .ghost: .clear
        }
        let foreground: Color = switch kind {
        case .plain: palette.ink
        case .primary: palette.onBlue
        case .ghost: palette.muted
        }
        configuration.label
            .font(RideFont.sans(small ? 13 : 14, kind == .primary ? .semibold : .regular))
            .foregroundStyle(foreground)
            .padding(.horizontal, small ? 10 : 14)
            .padding(.vertical, small ? 4 : 8)
            .background(background, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(border, lineWidth: 1))
            .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.45)
            .contentShape(Rectangle())
    }
}

struct RidePill: View {
    enum Tone { case ok, warn, busy }

    let text: String
    let tone: Tone
    @Environment(\.cardPalette) private var palette

    init(_ text: String, _ tone: Tone) {
        self.text = text
        self.tone = tone
    }

    var body: some View {
        let (fill, ink): (Color, Color) = switch tone {
        case .ok: (palette.greenSoft, palette.green)
        case .warn: (palette.amberSoft, palette.amberInk)
        case .busy: (palette.blueSoft, palette.blue)
        }
        Text(text)
            .font(RideFont.sans(12))
            .foregroundStyle(ink)
            .lineLimit(1)
            .padding(.horizontal, 9)
            .padding(.vertical, 2)
            .background(fill, in: Capsule())
    }
}

struct RideLog: View {
    let text: String?

    var body: some View {
        if let text, !text.isEmpty {
            ScrollViewReader { proxy in
                ScrollView {
                    Text(text.trimmingCharacters(in: .newlines))
                        .font(RideFont.mono(12))
                        .lineSpacing(2)
                        .foregroundStyle(Color(hex: 0xb8e0c4))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .id("end")
                }
                .frame(maxHeight: 90)
                .fixedSize(horizontal: false, vertical: true)
                .onChange(of: text) { _, _ in proxy.scrollTo("end", anchor: .bottom) }
                .onAppear { proxy.scrollTo("end", anchor: .bottom) }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color(hex: 0x141b2d), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
    }
}

struct RideField: View {
    let label: String
    let placeholder: String
    @Binding var text: String
    var secure = false
    @Environment(\.cardPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(RideFont.sans(13)).foregroundStyle(palette.ink)
            Group {
                if secure {
                    SecureField(placeholder, text: $text)
                } else {
                    TextField(placeholder, text: $text)
                }
            }
            .textFieldStyle(.plain)
            .font(RideFont.sans(14))
            .foregroundStyle(palette.ink)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(palette.paper, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(palette.line, lineWidth: 1))
        }
    }
}

struct RideHeading: View {
    let eyebrow: String
    let title: String
    var lead: String?
    /// When set, an "i" button beside the title shows this in a popover.
    var info: String?
    var infoTitle: String?
    @Environment(\.cardPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(eyebrow.uppercased())
                .font(RideFont.sans(12, .bold))
                .tracking(1.44)
                .foregroundStyle(palette.blue)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title)
                    .font(RideFont.serif(30))
                    .foregroundStyle(palette.ink)
                    .lineSpacing(1)
                    .fixedSize(horizontal: false, vertical: true)
                if let info { RideInfoButton(title: infoTitle, text: info) }
            }
            if let lead {
                Text(lead)
                    .font(RideFont.sans(15))
                    .foregroundStyle(palette.body)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct RideInfoButton: View {
    var title: String?
    let text: String
    @State private var showing = false
    @Environment(\.cardPalette) private var palette

    var body: some View {
        Button { showing.toggle() } label: {
            Text("i")
                .font(.custom("Iowan Old Style", size: 13).italic().weight(.semibold))
                .foregroundStyle(palette.muted)
                .frame(width: 18, height: 18)
                .overlay(Circle().strokeBorder(palette.muted, lineWidth: 1.2))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(title ?? "More about this")
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 6) {
                if let title {
                    Text(title).font(RideFont.sans(13, .semibold))
                }
                Text(text)
                    .font(RideFont.sans(13))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(width: 280, alignment: .leading)
            .padding(14)
        }
    }
}
