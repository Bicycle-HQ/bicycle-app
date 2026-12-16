import Foundation
import Base
import Runtime

/// The process entry point. Checks run inside the app binary because no other target may import this `executableTarget`.
/// `main()` stays synchronous: headless work runs in a `Task` while the main thread parks on the run loop.
@main
enum CanvasMacEntry {
    static func main() {
        // First, before anything can trace: `Trace` drops lines until a tracer is installed.
        Trace.install(StderrTracer())
        // Before any processor or coordinator can write to it.
        BicycleState.install(InMemoryStateStore())
        let arguments = Array(CommandLine.arguments.dropFirst())

        // Each subcommand lives here because it needs types only this target links.
        let subcommand = arguments.first
        #if DEBUG
        if subcommand == "install-skills" {
            exit(BundledSkillInstaller.runCheck(arguments: Array(arguments.dropFirst())))
        }
        if subcommand == "agent-diagnostics" {
            exit(AgentDiagnosticsCheck.run(arguments: Array(arguments.dropFirst())))
        }
        #endif
        var checks = ["flow", "speak", "loadcheck", "sim", "demo-seed", "recent-sessions", "connected-apps", "app-usage",
                      "replay-decide", "picture-check"]
        #if DEBUG
        checks.append("topology")
        checks.append("action-check")
        checks.append("screen-render")
        #endif
        guard let subcommand, checks.contains(subcommand) else {
            #if DEBUG
            // Before the app object exists, because the data folder is redirected here.
            if let status = ScenarioLaunch.configure(arguments: arguments) { exit(status) }
            if ScenarioLaunch.current != nil {
                CanvasMacApp.main()
                return
            }
            #endif
            // Before the app object exists: the model reads defaults as it is built.
            LegacyBundleMigration.run()
            CanvasMacApp.main()
            return
        }

        let checkArguments = Array(arguments.dropFirst())
        Task {
            let status: Int32
            switch subcommand {
            case "speak": status = await SpeakCheck.run(arguments: checkArguments)
            case "loadcheck": status = await LoadCheck.run(arguments: checkArguments)
            case "sim": status = await SimCheck.run(arguments: checkArguments)
            case "recent-sessions": status = RecentSessionsCheck.run(arguments: checkArguments)
            case "connected-apps": status = await ConnectedAppsCheck.run(arguments: checkArguments)
            case "app-usage": status = await AppUsageCheck.run(arguments: checkArguments)
            case "replay-decide": status = ReplayDecideCheck.run(arguments: checkArguments)
            case "picture-check": status = await PictureCheck.run(arguments: checkArguments)
            #if DEBUG
            case "demo-seed": status = await DemoSeed.run(arguments: checkArguments)
            case "topology": status = await TopologyCheck.run(arguments: checkArguments)
            case "action-check": status = await ActionCheck.run(arguments: checkArguments)
            case "screen-render": status = await ScreenSnapshots.runCheck(arguments: checkArguments)
            #endif
            default: status = await FlowCheck.run(arguments: checkArguments)
            }
            exit(status)
        }
        RunLoop.main.run()
    }
}
