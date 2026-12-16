import Foundation

extension ModelTrace {
    /// Media is described by size, never kept.
    public static func semanticPayload(_ value: Any) -> Any {
        if let data = value as? Data { return ["byteCount": data.count, "mediaPolicy": "metadata-only"] }
        if type(of: value) == [Float].self, let samples = value as? [Float] { return ["sampleCount": samples.count, "mediaPolicy": "metadata-only"] }
        if type(of: value) == [UInt8].self, let bytes = value as? [UInt8] { return ["byteCount": bytes.count, "mediaPolicy": "metadata-only"] }
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number }
        if let url = value as? URL { return ["artifactReference": url.absoluteString] }
        let mirror = Mirror(reflecting: value)
        if mirror.displayStyle == .optional {
            return mirror.children.first.map { semanticPayload($0.value) } ?? NSNull()
        }
        if mirror.displayStyle == .collection || mirror.displayStyle == .set {
            return mirror.children.map { semanticPayload($0.value) }
        }
        if let dictionary = value as? [String: String] { return dictionary }
        if mirror.displayStyle == .class { return ["type": String(describing: type(of: value))] }
        if mirror.displayStyle == .enum {
            if mirror.children.isEmpty { return String(describing: value) }
        }
        var result: [String: Any] = ["type": String(describing: type(of: value))]
        for (index, child) in mirror.children.enumerated() {
            result[child.label ?? String(index)] = semanticPayload(child.value)
        }
        return result
    }
}
