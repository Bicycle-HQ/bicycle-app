import Base
import Foundation
import Stage

/// Read at paste time so every turn's context carries the content, not a bare address. Nothing here runs on a turn.
extension AppModel {

    /// Once per paste.
    func startReadingPastedPullRequest(_ item: PastedItem) {
        guard item.kind == .link, let pr = PullRequestRef.first(in: item.text) else { return }
        let store = PastedContentStore.shared
        let islandID = item.islandID
        guard store.content(islandID: islandID) == nil else { return }
        store.expect(.host, islandID: islandID)
        Task.detached(priority: .utility) {
            let content = await Self.changeMapBuilder.pullRequestContent(pr)
            store.finish(.host, islandID: islandID, content)
        }
    }

    /// A local dev server's page is not read (`PreviewIslandView`).
    func expectPastedPage(_ item: PastedItem, url: URL, trust: PreviewTrust) {
        guard trust != .local, pastedLinkRouter.handler(for: url) == nil else { return }
        PastedContentStore.shared.expect(.page, islandID: item.islandID)
    }

    /// A site's error page (HTTP 400 or more) is not the page the link names.
    func pastedPageLoaded(_ page: LoadedPreviewPage, islandID: String) {
        let content: PastedContent
        if let status = page.status, status >= 400 {
            content = .unreadable("the site answered with HTTP \(status), which can mean it needs a sign-in")
        } else {
            content = .read(title: page.title, text: page.text, via: "the page in the Preview island")
        }
        guard PastedContentStore.shared.finish(.page, islandID: islandID, content) else { return }
        Trace.line("paste content: page \(content.traceName) island=\(islandID) chars=\(content.characters)"
                   + (content.unreadableReason.map { " reason=\($0)" } ?? ""))
    }

    func pastedPageFailed(_ reason: String, islandID: String) {
        guard PastedContentStore.shared.finish(.page, islandID: islandID, .unreadable(reason)) else { return }
        Trace.line("paste content: page unreadable island=\(islandID) reason=\(reason)")
    }
}

extension GitHubSnapshot {
    var pastedContent: PastedContent {
        var lines = [heading]
        var facts: [String] = []
        if let state { facts.append("state \(state.rawValue)") }
        if let author { facts.append("by \(author)") }
        if !labels.isEmpty { facts.append("labels " + labels.joined(separator: ", ")) }
        if !facts.isEmpty { lines.append(facts.joined(separator: ", ")) }
        lines.append("Description:\n" + (body.isEmpty ? "(none)" : body))
        return .read(title: title, text: lines.joined(separator: "\n"), via: "GitHub, signed in")
    }
}
