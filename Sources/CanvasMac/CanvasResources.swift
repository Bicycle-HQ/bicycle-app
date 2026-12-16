import Foundation

/// Looks in `Contents/Resources` first: `Bundle.module` needs the bundle in the app root (rejected by Developer ID signing) or the build machine's `.build` path.
enum CanvasResources {
    /// SwiftPM names a target's bundle `<package>_<target>.bundle`.
    static let bundleName = "CanvasMac_CanvasMac.bundle"

    static let bundle: Bundle = {
        if let resources = Bundle.main.resourceURL,
           let bundled = Bundle(url: resources.appendingPathComponent(bundleName, isDirectory: true)) {
            return bundled
        }
        return Bundle.module
    }()
}
