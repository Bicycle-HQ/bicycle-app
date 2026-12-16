import Base
import Foundation

/// Bicycle owns the voice list; a failed fetch keeps the cached or built-in list.
public enum BicycleVoiceCatalogue {
    // URLRequest is FoundationNetworking, which WASI lacks.
    #if !os(WASI)
    @discardableResult
    public static func refresh(baseURL: String? = nil) async -> [BicycleCloudVoice] {
        let base = (baseURL ?? BicycleGateway.baseURL).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: base + "/v1/audio/voices") else { return BicycleCloudVoice.offered }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 10
        guard let (data, response) = try? await BicycleAuthorization.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let voices = parse(data)
        else { return BicycleCloudVoice.offered }
        BicycleCloudVoice.remember(voices)
        return BicycleCloudVoice.offered
    }
    #endif

    /// A voice without `expressive` (an older server) is not expressive.
    static func parse(_ data: Data) -> [(id: String, name: String, expressive: Bool)]? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = object["voices"] as? [[String: Any]]
        else { return nil }
        let voices = list.compactMap { entry -> (id: String, name: String, expressive: Bool)? in
            guard let id = entry["id"] as? String, !id.isEmpty else { return nil }
            return (id, entry["name"] as? String ?? "", entry["expressive"] as? Bool ?? false)
        }
        return voices.isEmpty ? nil : voices
    }
}
