import Foundation

/// Returns a bundled model directory by name, or nil to download it instead.
public typealias ModelBundleProvider = @Sendable (String) -> URL?

/// Looks inside `Bundle.main.resourcePath`; nil when the directory is missing.
public let defaultModelBundleProvider: ModelBundleProvider = { directory in
    guard let resourcePath = Bundle.main.resourcePath else { return nil }
    let path = URL(fileURLWithPath: resourcePath).appendingPathComponent(directory)
    guard FileManager.default.fileExists(atPath: path.path) else { return nil }
    return path
}
