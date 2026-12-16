import SwiftUI

struct FileTreeView: View {
    let files: BoardFilesModel
    let open: (String) -> Void
    @State private var query = ""

    private var statusByPath: [String: FileChangeStatus] {
        Dictionary(files.changes.map { ($0.path, $0.status) }, uniquingKeysWith: { first, _ in first })
    }

    var body: some View {
        VStack(spacing: 0) {
            TextField("Filter files", text: $query)
                .textFieldStyle(.roundedBorder)
                .padding(Space.xl)
            if query.isEmpty {
                List {
                    OutlineGroup(files.tree, children: \.children) { node in row(node) }
                }
                .listStyle(.sidebar)
            } else {
                let matches = Self.flatten(files.tree).filter { !$0.isFolder && Self.fuzzy(query, $0.path) }
                List(matches) { node in row(node, showsPath: true) }
                    .listStyle(.sidebar)
            }
        }
    }

    private func row(_ node: FileTreeNode, showsPath: Bool = false) -> some View {
        HStack(spacing: Space.sm) {
            Image(systemName: node.isFolder ? "folder" : "doc")
                .foregroundStyle(.secondary)
            Text(showsPath ? node.path : node.name).font(Typography.body).lineLimit(1).truncationMode(.head)
            Spacer()
            if let status = statusByPath[node.path] {
                Text(status.letter)
                    .font(Typography.code.weight(.semibold))
                    .foregroundStyle(status.color)
                    .accessibilityLabel(status.rawValue)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { if !node.isFolder { open(node.path) } }
    }

    static func flatten(_ nodes: [FileTreeNode]) -> [FileTreeNode] {
        nodes.flatMap { [$0] + flatten($0.children ?? []) }
    }

    static func fuzzy(_ query: String, _ text: String) -> Bool {
        var rest = Substring(text.lowercased())
        for character in query.lowercased() where !character.isWhitespace {
            guard let found = rest.firstIndex(of: character) else { return false }
            rest = rest[rest.index(after: found)...]
        }
        return true
    }
}
