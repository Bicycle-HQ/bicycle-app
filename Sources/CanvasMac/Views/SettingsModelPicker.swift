import Base
import SwiftUI

/// Every list ends in `Other…`: model ids ship faster than we do.
struct ModelIDPicker: View {
    let options: [ModelOption]
    @Binding var value: String
    var placeholder = "Model id"
    let onChange: () -> Void

    /// Latched: without it the picker snaps back because the value is still a known id.
    @State private var typing = false

    private static let otherTag = "\u{1}other"

    private var isKnown: Bool { options.contains { $0.id == value } }
    private var showingBox: Bool { typing || !isKnown }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            Picker("Model", selection: selection) {
                ForEach(options) { option in
                    Text(option.id).tag(option.id)
                }
                Divider()
                Text("Other…").tag(Self.otherTag)
            }
            .labelsHidden()
            .pickerStyle(.menu)

            if showingBox {
                TextField(placeholder, text: $value)
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .onSubmit(onChange)
                    .onChange(of: value) { _, _ in onChange() }
            }
        }
        .onAppear { typing = !isKnown }
    }

    private var selection: Binding<String> {
        Binding(
            get: { showingBox ? Self.otherTag : value },
            set: { picked in
                guard picked != Self.otherTag else {
                    typing = true
                    return
                }
                typing = false
                value = picked
                onChange()
            }
        )
    }
}
