import Stage
import SwiftUI

/// Drawn in screen points, so the canvas-unit title size is multiplied back by `zoom`.
struct IslandPlacardView: View {
    let label: String
    /// Dropped when empty or when it only repeats the name.
    let about: String
    let zoom: CGFloat
    /// Canvas units; the title size is solved against it.
    let canvasSize: CGSize

    private var titlePointSize: CGFloat {
        IslandHostModel.placardTitlePointSize(canvasWidth: canvasSize.width, zoom: zoom) * zoom
    }

    private var showsAbout: Bool {
        !about.isEmpty && about != label
    }

    private var aboutPointSize: CGFloat {
        max(IslandHostModel.placardMinimumScreenSize, titlePointSize * 0.72)
    }

    var body: some View {
        VStack(spacing: Space.xs) {
            Text(label)
                .font(.system(size: titlePointSize, weight: .semibold))
                .lineLimit(2)
                .minimumScaleFactor(0.6)
                .multilineTextAlignment(.center)

            if showsAbout {
                Text(about)
                    .font(.system(size: aboutPointSize))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .minimumScaleFactor(0.8)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(Space.sm)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
