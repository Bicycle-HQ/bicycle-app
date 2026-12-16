import Foundation

/// The whole island scene, persisted so a board restores what it looked like, doodles included.
/// `elementsJSON` is the page's element array verbatim: `IslandElement`'s lossy decode would empty a freehand stroke.
public struct IslandScene: Codable, Equatable, Sendable {
    public var elementsJSON: String
    public var scrollX: Double
    public var scrollY: Double
    public var zoom: Double

    public init(elementsJSON: String, scrollX: Double = 0, scrollY: Double = 0, zoom: Double = 1) {
        self.elementsJSON = elementsJSON
        self.scrollX = scrollX
        self.scrollY = scrollY
        self.zoom = zoom
    }

    public init(elementsJSON: String, appState: AppState) {
        self.init(
            elementsJSON: elementsJSON,
            scrollX: appState.scrollX, scrollY: appState.scrollY, zoom: appState.zoom
        )
    }

    /// The viewport keys Excalidraw restores (`scrollX`, `scrollY`, `zoom`); `zoom` is flattened from `{ value }` on the page.
    public struct AppState: Codable, Equatable, Sendable {
        public var scrollX: Double
        public var scrollY: Double
        public var zoom: Double

        public init(scrollX: Double = 0, scrollY: Double = 0, zoom: Double = 1) {
            self.scrollX = scrollX
            self.scrollY = scrollY
            self.zoom = zoom
        }

        /// A NaN scroll makes the canvas draw nothing, so an unusable viewport is never stored or sent.
        public var isUsable: Bool {
            scrollX.isFinite && scrollY.isFinite && zoom.isFinite && zoom > 0
        }

        /// Tolerant: a bad viewport decodes to `nil`, never dropping the whole `change` message.
        public struct Wire: Decodable, Sendable {
            public let appState: AppState?

            private enum CodingKeys: String, CodingKey { case scrollX, scrollY, zoom }

            public init(from decoder: any Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                let scrollX = try? container.decodeIfPresent(Double.self, forKey: .scrollX)
                let scrollY = try? container.decodeIfPresent(Double.self, forKey: .scrollY)
                let zoom = try? container.decodeIfPresent(Double.self, forKey: .zoom)
                guard let x = scrollX ?? nil, let y = scrollY ?? nil, let z = zoom ?? nil else {
                    appState = nil
                    return
                }
                let candidate = AppState(scrollX: x, scrollY: y, zoom: z)
                appState = candidate.isUsable ? candidate : nil
            }
        }
    }

    public var appState: AppState {
        AppState(scrollX: scrollX, scrollY: scrollY, zoom: zoom)
    }
}
