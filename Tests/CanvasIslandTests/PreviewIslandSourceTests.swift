import Foundation
import Testing
@testable import Base

/// `CanvasMac` is an executable target, so this focused check verifies the
/// preview host's security boundary at source level. The WebKit delegate itself
/// is deliberately kept outside CanvasCore: a local site preview must never
/// inherit the trusted island bridge.
@Suite("Preview island host")
struct PreviewIslandSourceTests {
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    private static var source: String {
        let file = repoRoot.appendingPathComponent(
            "Sources/CanvasMac/Views/BoardCanvas/PreviewIslandView.swift"
        )
        return (try? String(contentsOf: file, encoding: .utf8)) ?? ""
    }

    @Test("preview uses a dedicated ephemeral WebKit host without injected capability")
    func usesDedicatedEphemeralHost() {
        #expect(Self.source.contains("PreviewWebHost"))
        #expect(Self.source.contains("websiteDataStore = .nonPersistent()"))
        #expect(!Self.source.contains("addScriptMessageHandler"))
        #expect(Self.source.contains("contentWorld: Coordinator.selectionWorld"))
    }

    @Test("preview rejects unapproved navigation and media permissions")
    func deniesUnapprovedCapabilities() {
        #expect(Self.source.contains("trust.allowsNavigation"))
        #expect(Self.source.contains("shouldPerformDownload"))
        #expect(Self.source.contains("decisionHandler(.deny)"))
        #expect(Self.source.contains("decisionHandler(.cancel)"))
    }

    @Test("preview does not reuse credentials or auto-accept authentication")
    func isolatesAuthentication() {
        #expect(Self.source.contains("configuration.urlCredentialStorage = nil"))
        #expect(Self.source.contains("NSURLAuthenticationMethodServerTrust"))
        #expect(Self.source.contains(".cancelAuthenticationChallenge"))
    }

    @Test("the served-preview controls are native SwiftUI and add no page bridge")
    func servedControlsStayOutsideThePage() {
        #expect(Self.source.contains("ServedPreviewState"))
        #expect(!Self.source.contains("addScriptMessageHandler"))
        #expect(Self.source.contains("contentWorld: Coordinator.selectionWorld"))
        #expect(Self.source.contains("message.frameInfo.isMainFrame"))
        #expect(Self.source.contains("guard trust == .local"))
    }
}
