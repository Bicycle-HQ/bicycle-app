import Foundation
import Work

// `swift run CanvasMac app-usage [live | logos]`: `live` uses the tour's 2 s deadline and saves nothing.
enum AppUsageCheck {
    static func run(arguments: [String]) async -> Int32 {
        if arguments.first == "logos" { return await logos() }
        let usage: AppUsage
        if arguments.first == "live" {
            usage = AgentAppUsage.scan()
            print("live scan ms=\(usage.ms) partial=\(usage.partial)")
        } else {
            guard let result = AppUsageStore.shared.countNow(reason: "check") else {
                print("a count is already running")
                return 1
            }
            usage = result.usage
            print("files=\(result.count.listed) read=\(result.count.read) ms=\(result.count.ms)"
                  + " partial=\(result.count.ledger.partial)")
        }
        print("apps=\(usage.apps.count) calls=\(usage.calls)")
        for app in usage.apps.prefix(10) {
            print("  \(app.name)\(app.domain.map { " (\($0))" } ?? ""): \(app.calls)")
            for action in app.actions.prefix(4) {
                print("    \(action.name): \(action.count)")
            }
        }
        return 0
    }

    private static func logos() async -> Int32 {
        let registry = HarnessRegistry.current
        let agents = registry.ids.filter { registry.adapter(for: $0)?.executablePath() != nil }
            .map { GuideTour.Agent(id: $0, name: registry.displayName(for: $0), signedIn: true) }
        let reading = await GuideConnections.read(agents: agents, reports: [:])
        let started = Date()
        let logos = await GuideConnections.logos(for: reading)
        let shown = GuideConnections.shown(reading, logos: logos)
        print("names=\(GuideConnections.uniqueApps(reading).count) logos=\(logos.count)"
              + " ms=\(Int(Date().timeIntervalSince(started) * 1000))")
        print("shown: " + shown.apps.map { "\($0.name) (\($0.agents.joined(separator: ", ")))" }
            .joined(separator: "; "))
        print("more: \(shown.more)")
        print("no logo: " + GuideConnections.uniqueApps(reading).map(\.name).filter { logos[$0] == nil }
            .joined(separator: ", "))
        return 0
    }
}
