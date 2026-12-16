import SwiftUI

struct PermissionAskToasts: View {
    let asks: PermissionAsks

    var body: some View {
        if !asks.prompts.isEmpty {
            VStack(spacing: Space.md) {
                ForEach(asks.prompts) { prompt in
                    toast(prompt)
                }
            }
            .padding(Space.xxl)
        }
    }

    private func toast(_ prompt: PermissionAsks.Prompt) -> some View {
        HStack(spacing: Space.xl) {
            Image(systemName: prompt.symbol)
                .font(Typography.title)
                .foregroundStyle(Color.accentColor)
                .frame(width: 36, height: 36)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: Space.md))
            VStack(alignment: .leading, spacing: Space.xs) {
                Text(prompt.title).font(Typography.prose.weight(.semibold))
                if !prompt.detail.isEmpty {
                    Text(prompt.detail).font(Typography.body).foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
                .padding(.trailing, Space.xl)
            Button(prompt.secondary) { asks.answer(prompt.kind, yes: false) }
                .buttonStyle(.borderless)
                .controlSize(.large)
            Button(prompt.primary) { asks.answer(prompt.kind, yes: true) }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
        }
        .padding(.horizontal, Space.xxl)
        .padding(.vertical, Space.xl)
        .fixedSize()
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Space.xl))
        .overlay(RoundedRectangle(cornerRadius: Space.xl).stroke(.quaternary))
        .accessibilityElement(children: .contain)
    }
}
