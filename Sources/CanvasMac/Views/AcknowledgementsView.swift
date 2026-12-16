import SwiftUI

struct Acknowledgement: Identifiable {
    let id = UUID()
    let name: String
    let author: String
    let license: String
    let url: String
    let note: String
}

/// CC-BY-4.0 requires attribution.
enum Acknowledgements {
    static let all: [Acknowledgement] = [
        .init(
            name: "Parakeet TDT-CTC 110M",
            author: "NVIDIA",
            license: "CC-BY-4.0",
            url: "https://huggingface.co/nvidia/parakeet-tdt_ctc-110m",
            note: "Speech recognition."
        ),
        .init(
            name: "Parakeet TDT 0.6B v3",
            author: "NVIDIA",
            license: "CC-BY-4.0",
            url: "https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3",
            note: "Speech recognition."
        ),
        .init(
            name: "Parakeet realtime-EOU 120M",
            author: "NVIDIA",
            license: "CC-BY-4.0",
            url: "https://huggingface.co/nvidia/parakeet-realtime-eou-120m",
            note: "End-of-utterance detection."
        ),
        .init(
            name: "PocketTTS",
            author: "Kyutai",
            license: "CC-BY-4.0",
            url: "https://kyutai.org",
            note: "On-device speech synthesis."
        ),
        .init(
            name: "LocalVQE",
            author: "LocalVQE contributors",
            license: "Apache-2.0",
            url: "https://github.com/localai-org/LocalVQE",
            note: "On-device echo removal."
        ),
        .init(
            name: "VoxLock",
            author: "Arbaz Siddiqui; weights fine-tuned from the REAL-TSE WeSep baseline by Ke Zhang",
            license: "Apache-2.0",
            url: "https://huggingface.co/arbazsiddiqui/voxlock",
            note: "On-device voice isolation. NOTICE: Contents/Resources/voxlock-NOTICE."
        ),
        .init(
            name: "FluidAudio",
            author: "FluidInference",
            license: "Apache-2.0",
            url: "https://github.com/FluidInference/FluidAudio",
            note: "Swift audio / on-device inference toolkit."
        ),
    ]
}

struct AcknowledgementsView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Acknowledgements").font(.title2.weight(.semibold))
                Text("Bicycle is built on work published by others. Models below are listed ahead of the voice stage that will use them.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(20)

            Divider()

            List(Acknowledgements.all) { item in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(item.name).font(.headline)
                        Text(item.license)
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(.quaternary, in: Capsule())
                    }
                    Text("\(item.author) — \(item.note)")
                        .font(.callout).foregroundStyle(.secondary)
                    if let url = URL(string: item.url) {
                        Link(item.url, destination: url).font(.caption)
                    }
                }
                .padding(.vertical, 4)
            }
            .listStyle(.inset)

            Divider()
            Text("CC-BY-4.0 requires attribution; no endorsement is implied. Apache-2.0 components retain their notices.")
                .font(.caption).foregroundStyle(.secondary)
                .padding(16)
        }
        .frame(width: 520, height: 520)
    }
}
