import AppKit
import Base

enum BicycleDocsLink {
    static let url = URL(string: "https://usebicycle.app/docs")!
    static let shown = "usebicycle.app/docs"

    static func open(from source: String) {
        Trace.line("docs link opened source=\(source)")
        NSWorkspace.shared.open(url)
    }
}
