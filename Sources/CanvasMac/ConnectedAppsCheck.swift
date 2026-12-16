import Base
import Foundation
import Work

// `swift run CanvasMac connected-apps`. Reads only; never prints Composio account ids or aliases. Built-in agents
// only: Bicycle does not know where an added agent keeps its MCP servers.
enum ConnectedAppsCheck {
    static func run(arguments: [String]) async -> Int32 {
        let home = NSHomeDirectory()
        let registry = HarnessRegistry.builtIn
        let composioURLNames = ComposioToolkits.serverNamesWithComposioURL(cwd: home, home: home)
        var composio: ComposioToolkits.Reading?
        for id in registry.ids {
            let name = registry.displayName(for: id)
            guard registry.adapter(for: id)?.executablePath() != nil else {
                print("\(name): not installed")
                continue
            }
            let entries = ConnectedAppsListing.fileEntries(for: id, cwd: home, home: home)
            print("\(name): " + (entries.isEmpty ? "no servers in its config files" : "\(entries.count) servers"))
            for entry in entries {
                print("  \(entry.name)")
                guard ComposioToolkits.isComposio(serverName: entry.name, composioURLNames: composioURLNames)
                else { continue }
                if composio == nil {
                    let started = Date()
                    composio = await ComposioToolkits.read()
                    print(String(format: "    (composio connections list read in %.1f s)",
                                 Date().timeIntervalSince(started)))
                }
                guard let composio else { continue }
                if let problem = composio.problemLine {
                    print("    \(problem)")
                } else if case let .toolkits(connected, stale) = composio {
                    print("    \(connected.count) connected, \(stale.count) need reconnecting")
                    print("    " + composio.appNames.joined(separator: ", "))
                }
            }
        }
        return 0
    }
}
