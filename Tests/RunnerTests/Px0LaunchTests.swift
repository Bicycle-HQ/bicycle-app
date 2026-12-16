import Foundation
import Testing
@testable import Runtime

@Suite("px0 launch")
struct Px0LaunchTests {
    @Test("px0 keeps today's flags and takes the port through the supervisor's placeholder")
    func keepsFlags() {
        let launch = Px0Launch.launch(binary: URL(fileURLWithPath: "/opt/homebrew/bin/px0"), root: "/repo")
        #expect(launch == .argv(executable: URL(fileURLWithPath: "/opt/homebrew/bin/px0"),
                                arguments: ["-port", "{port}", "-no-open", "-no-lsp", "-no-agent",
                                            "-no-telemetry", "-quiet", "/repo"]))
    }
}
