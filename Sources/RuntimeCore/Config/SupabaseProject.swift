import Foundation

/// The publishable key is safe in the client. `SUPABASE_URL`/`SUPABASE_PUBLISHABLE_KEY` override it for local development.
public enum SupabaseProject {
    public static let url: String = configured("SUPABASE_URL")
        .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
        ?? "https://ovmxoktweuqsardszshx.supabase.co"

    public static let publishableKey: String = configured("SUPABASE_PUBLISHABLE_KEY")
        ?? "sb_publishable_-hXG4rEMb3LsKfp50mTLDg__7WufoQ-"

    public static let callbackScheme = "canvas"
    public static let redirectURL = "canvas://auth-callback"

    private static func configured(_ key: String) -> String? {
        let process = ProcessInfo.processInfo.environment[key]
        let dotEnv = DotEnv.parse(at: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".env"))[key]
        let value = (process ?? dotEnv ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}
