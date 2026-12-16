import SwiftUI

struct BicycleMoveSummary: View {
    let move: BicycleMove

    var body: some View {
        VStack(alignment: .leading, spacing: Space.lg) {
            ForEach(move.items, id: \.part) { item in
                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text("\(item.part.name): \(item.from) → Bicycle Cloud")
                        .font(Typography.body.weight(.medium))
                    Text(item.part.leaves)
                        .font(Typography.label)
                        .foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(Space.xl)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

struct BicycleMoveStatus: View {
    let parts: Set<BicycleMove.Part>
    @State private var account = BicycleAccount.shared

    init(_ parts: Set<BicycleMove.Part>) {
        self.parts = parts
    }

    init(_ part: BicycleMove.Part) {
        self.parts = [part]
    }

    var body: some View {
        if !account.pendingParts.isDisjoint(with: parts) {
            Label("Waiting for sign-in", systemImage: "clock")
                .font(Typography.label)
                .foregroundStyle(.secondary)
        } else if !account.notMovedParts.isDisjoint(with: parts) {
            Text("Not moved. Sign in to use Bicycle Cloud.")
                .font(Typography.label)
                .foregroundStyle(Palette.warning)
        }
    }
}
