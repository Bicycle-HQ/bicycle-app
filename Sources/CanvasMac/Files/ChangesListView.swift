import SwiftUI

/// Generated files sit in a collapsed "Other" section.
struct ChangesListView: View {
    let changes: [FileChange]
    let selectedPath: String?
    let select: (String) -> Void

    @AppStorage("filesPanelTreeList") private var asTree = false
    @State private var showsOther = false
    @State private var showsTooling = false

    private var main: [FileChange] { changes.filter { !$0.isGenerated && !$0.isTooling } }
    private var other: [FileChange] { changes.filter { $0.isGenerated && !$0.isTooling } }
    private var tooling: [FileChange] { changes.filter(\.isTooling) }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Picker("", selection: $asTree) {
                    Text("Flat").tag(false)
                    Text("Tree").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
            }
            .padding(.horizontal, Space.xl)
            .padding(.bottom, Space.xs)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    rows(main)
                    group("Other", other, shown: $showsOther)
                    group("Canvas and agent files", tooling, shown: $showsTooling)
                }
            }
        }
    }

    @ViewBuilder private func group(_ title: String, _ list: [FileChange], shown: Binding<Bool>) -> some View {
        if !list.isEmpty {
            Button {
                shown.wrappedValue.toggle()
            } label: {
                HStack(spacing: Space.xs) {
                    Image(systemName: shown.wrappedValue ? "chevron.down" : "chevron.right")
                    Text("\(title) (\(list.count))")
                }
                .font(Typography.label)
                .foregroundStyle(.secondary)
                .padding(.horizontal, Space.xl)
                .padding(.vertical, Space.xs)
            }
            .buttonStyle(.plain)
            if shown.wrappedValue { rows(list) }
        }
    }

    @ViewBuilder private func rows(_ list: [FileChange]) -> some View {
        if asTree {
            let groups = Dictionary(grouping: list, by: \.folder)
            ForEach(groups.keys.sorted(), id: \.self) { folder in
                Text(folder.isEmpty ? "./" : folder + "/")
                    .font(Typography.label)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Space.xl)
                    .padding(.top, Space.xs)
                ForEach(groups[folder] ?? []) { row($0, indent: true) }
            }
        } else {
            ForEach(list) { row($0, indent: false) }
        }
    }

    private func row(_ change: FileChange, indent: Bool) -> some View {
        Button {
            select(change.path)
        } label: {
            HStack(spacing: Space.md) {
                Text(change.status.letter)
                    .font(Typography.code.weight(.semibold))
                    .foregroundStyle(change.status.color)
                    .frame(width: 12)
                Text(change.name).font(Typography.body.weight(.semibold)).lineLimit(1)
                if !indent, !change.folder.isEmpty {
                    Text(change.folder).font(Typography.label).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.head)
                }
                Spacer(minLength: Space.md)
                TotalsText(added: change.added, removed: change.removed)
            }
            .padding(.leading, indent ? Space.xxxl : Space.xl)
            .padding(.trailing, Space.xl)
            .padding(.vertical, Space.xs)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selectedPath == change.path ? Color.accentColor.opacity(0.15) : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(change.path)
        .accessibilityLabel("\(change.status == .untracked ? "new, not tracked" : change.status.rawValue) \(change.path), \(change.added) added, \(change.removed) removed")
    }
}

extension FileChangeStatus {
    var color: Color {
        switch self {
        case .added: Palette.success
        case .untracked: Color.accentColor
        case .deleted: Palette.danger
        case .modified, .renamed: Palette.warning
        case .binary: .secondary
        }
    }
}
