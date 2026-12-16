import Foundation

public enum BicycleGateway {
    /// `SARAL_BASE_URL` (environment or `.env`) overrides it for local development only.
    public static let baseURL: String = {
        let process = ProcessInfo.processInfo.environment["SARAL_BASE_URL"]
        let dotEnv = DotEnv.parse(at: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".env"))["SARAL_BASE_URL"]
        let configured = (process ?? dotEnv ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return configured.isEmpty ? "https://api-backend.usebicycle.app" : configured.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }()
}
