import Foundation

/// Controls and a pure calculation on the writer's example. No reviewer model.
public struct ExampleExperiment: Equatable, Sendable, Codable {
    public struct Input: Equatable, Sendable, Codable {
        public struct Option: Equatable, Sendable, Codable {
            public var value: String
            public var label: String
        }
        public var id: String
        public var label: String
        public var kind: String
        public var value: String
        public var min: Double?
        public var max: Double?
        public var step: Double?
        public var options: [Option]

        public var jsonObject: [String: Any] {
            var out: [String: Any] = ["id": id, "label": label, "kind": kind,
                                      "value": kind == "number" ? (Double(value) ?? 0) as Any : value]
            if let min { out["min"] = min }
            if let max { out["max"] = max }
            if let step { out["step"] = step }
            if !options.isEmpty { out["options"] = options.map { ["value": $0.value, "label": $0.label] } }
            return out
        }
    }

    public var title: String
    public var inputs: [Input]
    public var compute: String

    public static func parse(_ object: [String: Any]) -> ExampleExperiment? {
        guard let compute = object["compute"] as? String, !compute.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let raw = object["inputs"] as? [[String: Any]], !raw.isEmpty else { return nil }
        var inputs: [Input] = []
        var ids = Set<String>()
        for item in raw.prefix(4) {
            guard let id = item["id"] as? String, !id.isEmpty, ids.insert(id).inserted else { continue }
            let kind = item["kind"] as? String ?? "number"
            let label = item["label"] as? String ?? id
            if kind == "number", let value = ExampleForm.number(item["value"]),
               let min = ExampleForm.number(item["min"]), let max = ExampleForm.number(item["max"]), min < max {
                let step = ExampleForm.number(item["step"]).flatMap { $0 > 0 ? $0 : nil } ?? (max - min) / 20
                inputs.append(Input(id: id, label: label, kind: kind, value: String(Swift.min(max, Swift.max(min, value))),
                                    min: min, max: max, step: step, options: []))
            } else if kind == "choice", let values = item["options"] as? [[String: Any]] {
                let options = values.compactMap { option -> Input.Option? in
                    guard let value = ExampleForm.text(option["value"]) else { return nil }
                    return Input.Option(value: value, label: option["label"] as? String ?? value)
                }
                guard let first = options.first else { continue }
                let wanted = ExampleForm.text(item["value"]) ?? first.value
                inputs.append(Input(id: id, label: label, kind: kind,
                                    value: options.contains { $0.value == wanted } ? wanted : first.value,
                                    min: nil, max: nil, step: nil, options: options))
            }
        }
        guard !inputs.isEmpty else { return nil }
        return ExampleExperiment(title: object["title"] as? String ?? "Try it", inputs: inputs, compute: compute)
    }

    public var jsonObject: [String: Any] {
        ["title": title, "inputs": inputs.map(\.jsonObject), "compute": compute]
    }

    public var defaultValues: [String: Any] {
        Dictionary(uniqueKeysWithValues: inputs.map { input in
            (input.id, input.kind == "number" ? (Double(input.value) ?? 0) as Any : input.value as Any)
        })
    }
}
