import Foundation

enum Config {
    /// Reads the Launch environment file ID from config.json at the project root.
    /// Falls back to the dist template value if config.json is missing.
    static let environmentFileId: String = {
        // Walk up from the bundle to find config.json at the project root
        // In SPM executable targets the bundle is next to the binary, so we
        // resolve relative to the source tree instead via a compile-time path.
        let configValue = _readConfigValue()
        return configValue ?? "YOUR_ENVIRONMENT_FILE_ID"
    }()

    private static func _readConfigValue() -> String? {
        // Try the app bundle first (works on both simulator and device)
        if let bundleURL = Bundle.main.url(forResource: "config", withExtension: "json"),
           let envId = _parseEnvironmentFileId(from: bundleURL) {
            return envId
        }

        // Fall back to filesystem paths (for `swift run` / CLI usage)
        let candidates = [
            URL(fileURLWithPath: "../config.json"),
            URL(fileURLWithPath: "../../config.json"),
            URL(fileURLWithPath: "config.json"),
            URL(fileURLWithPath: #file)
                .deletingLastPathComponent() // AirlockTestHarness/
                .deletingLastPathComponent() // TestApp/
                .deletingLastPathComponent() // ios/
                .deletingLastPathComponent() // Airlock/
                .appendingPathComponent("config.json")
        ]

        for url in candidates {
            if let envId = _parseEnvironmentFileId(from: url.standardizedFileURL) {
                return envId
            }
        }
        return nil
    }

    private static func _parseEnvironmentFileId(from url: URL) -> String? {
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let launch = json["launch"] as? [String: Any],
              let envId = launch["environment_file_id"] as? String,
              envId != "YOUR_ENVIRONMENT_FILE_ID" else {
            return nil
        }
        return envId
    }
}
