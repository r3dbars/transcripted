import AppKit
import SwiftUI
#if canImport(TranscriptedCore)
import TranscriptedCore
#endif

final class MeetingSourceAppIconCache: @unchecked Sendable {
    enum Icon: Sendable {
        case application(CGImage, name: String)
        case genericCall
    }

    private final class Entry {
        let icon: Icon
        init(icon: Icon) { self.icon = icon }
    }

    static let shared = MeetingSourceAppIconCache()
    // Both Launch Services and NSImage rasterization can block. The queue also
    // makes a burst of rows for the same app share a single lookup.
    private let queue = DispatchQueue(label: "Transcripted.MeetingSourceAppIcon", qos: .utility)
    private let entries = NSCache<NSString, Entry>()
    private let installedIcon: @Sendable (String) -> Icon?

    init(installedIcon: @escaping @Sendable (String) -> Icon? = { lookupInstalledIcon(bundleID: $0) }) {
        self.installedIcon = installedIcon
        entries.countLimit = 64
    }

    func icon(for sourceApp: String?) async -> Icon? {
        guard let sourceApp else { return nil }
        if sourceApp == TranscriptFrontmatter.browserCallSourceApp { return .genericCall }
        return await withCheckedContinuation { continuation in
            queue.async {
                let key = sourceApp as NSString
                if let entry = self.entries.object(forKey: key) {
                    continuation.resume(returning: entry.icon)
                    return
                }
                let icon = self.installedIcon(sourceApp) ?? .genericCall
                self.entries.setObject(Entry(icon: icon), forKey: key)
                continuation.resume(returning: icon)
            }
        }
    }

    private static func lookupInstalledIcon(bundleID: String) -> Icon? {
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID),
              FileManager.default.fileExists(atPath: appURL.path) else { return nil }
        let image = NSWorkspace.shared.icon(forFile: appURL.path)
        var iconRect = NSRect(x: 0, y: 0, width: 26, height: 26)
        guard let bitmap = image.cgImage(forProposedRect: &iconRect, context: nil, hints: nil) else { return nil }
        return .application(bitmap, name: appURL.deletingPathExtension().lastPathComponent)
    }
}

struct MeetingSourceAppIcon: View {
    let sourceApp: String

    @State private var icon: MeetingSourceAppIconCache.Icon?

    var body: some View {
        Group {
            switch icon {
            case .application(let image, let name):
                Image(image, scale: 1, label: Text(name))
                    .resizable()
                    .scaledToFit()
                    .frame(width: 13, height: 13)
                    .saturation(0)
                    .opacity(0.8)
                    .help(name)
            case .genericCall:
                Image(systemName: "video")
                    .font(DesignTokens.IconSize.chevron.font(weight: .medium))
                    .foregroundStyle(LibraryTokens.ink3)
                    .frame(width: 13, height: 13)
                    .help("Call app")
                    .accessibilityLabel("Call app")
            case nil:
                Color.clear.frame(width: 13, height: 13).accessibilityHidden(true)
            }
        }
        .task {
            icon = await MeetingSourceAppIconCache.shared.icon(for: sourceApp)
        }
    }
}
