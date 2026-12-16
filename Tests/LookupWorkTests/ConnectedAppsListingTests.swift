import Foundation
import Testing
@testable import Work

// VOI-205: the Background agent settings page lists the MCP servers each
// harness will load. These fixtures are the shapes each CLI printed on this
// machine on 2026-09-26, with paths shortened.

@Suite struct ConnectedAppsListingTests {

    @Test func claudeMCPListGivesReadableNamesAndStatus() {
        let output = """
            Checking MCP server health…

            claude.ai Gmail: https://gmailmcp.googleapis.com/mcp/v1 - ✔ Connected
            claude.ai Slack: https://mcp.slack.com/mcp - ! Needs authentication
            plugin:linear:linear: https://mcp.linear.app/mcp (HTTP) - ✔ Connected
            plugin:episodic-memory:episodic-memory: node /path/to/mcp-server-wrapper.js - ✔ Connected
            pencil: /private/var/out/mcp-server-darwin-arm64 --app desktop - ✘ Failed to connect — ENOENT: no such file
            claude.ai Vercel: https://mcp.vercel.com - ! Connected · tools fetch failed — Request timed out

            """
        let entries = ConnectedAppsListing.parseClaudeMCPList(output)
        #expect(entries == [
            .init(name: "Gmail", status: .connected),
            .init(name: "Slack", status: .needsAuthentication),
            .init(name: "linear", status: .connected),
            .init(name: "episodic-memory", status: .connected),
            .init(name: "pencil", status: .failed),
            .init(name: "Vercel", status: .failed),
        ])
    }

    @Test func codexMCPListJSONSkipsDisabledServers() throws {
        let json = #"""
            [
              {"name": "codex_app", "enabled": true, "disabled_reason": null,
               "transport": {"type": "stdio", "command": "/bin/launch"}},
              {"name": "computer-use", "enabled": false, "disabled_reason": null,
               "transport": {"type": "stdio", "command": "./client"}},
              {"name": "investment-portfolio", "enabled": true, "disabled_reason": null,
               "transport": {"type": "streamable_http", "url": "https://example.test/mcp"}}
            ]
            """#
        let entries = try #require(ConnectedAppsListing.parseCodexMCPListJSON(Data(json.utf8)))
        #expect(entries == [
            .init(name: "codex_app", status: .configured),
            .init(name: "investment-portfolio", status: .configured),
        ])
        #expect(ConnectedAppsListing.parseCodexMCPListJSON(Data("not json".utf8)) == nil)
    }

    @Test func openCodeMCPListStripsEscapesAndReadsMarkedLines() {
        let output = "\u{1B}[0m\n"
            + "┌  MCP Servers\n"
            + "│\n"
            + "●  ✗ pencil \u{1B}[90mfailed\n"
            + "│      ENOENT: no such file or directory, posix_spawn '/private/var/out/mcp-server'\n"
            + "│      \u{1B}[90m/private/var/out/mcp-server --app desktop\n"
            + "│\n"
            + "●  ✓ railway \u{1B}[90mconnected\n"
            + "│      \u{1B}[90mrailway mcp\n"
            + "│\n"
            + "└  2 server(s)\n"
        let entries = ConnectedAppsListing.parseOpenCodeMCPList(output)
        #expect(entries == [
            .init(name: "pencil", status: .failed),
            .init(name: "railway", status: .connected),
        ])
    }
}
