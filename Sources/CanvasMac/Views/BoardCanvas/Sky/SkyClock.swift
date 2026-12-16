import Foundation
import SwiftUI

/// Both windows read the scheme here so they cross day/night at the same moment. The Metal sky reads `SkyPalette.current()` itself.
@MainActor
@Observable
final class SkyClock {
    static let shared = SkyClock()

    private(set) var palette: SkyPalette
    /// Assigned only on change, so scheme-only views are not re-evaluated every tick.
    private(set) var colorScheme: ColorScheme

    private var timer: Timer?

    private init() {
        let palette = SkyPalette.current()
        self.palette = palette
        self.colorScheme = palette.colorScheme
        // Common modes, so an open menu or a scroll does not hold the tick back.
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick() {
        let next = SkyPalette.current()
        palette = next
        if next.colorScheme != colorScheme { colorScheme = next.colorScheme }
    }
}
