import Base
import Runtime
import Perceive
import Work
import AppKit
import Foundation

@MainActor
enum AppKitSurfaces {
    /// Image and file check first: a file copied in Finder also carries its path as a plain string.
    static func readClipboard() -> PasteClassifier.Pasteboard {
        let pasteboard = NSPasteboard.general
        let types = pasteboard.types ?? []
        let holdsImageOrFile = types.contains(.fileURL)
            || pasteboard.canReadObject(forClasses: [NSImage.self], options: nil)
        let urlString: String? = types.contains(.URL)
            ? (pasteboard.readObjects(forClasses: [NSURL.self], options: nil)?.first as? URL)?.absoluteString
            : nil
        return PasteClassifier.Pasteboard(string: pasteboard.string(forType: .string),
                                          urlString: urlString,
                                          holdsImageOrFile: holdsImageOrFile)
    }

    /// PNG, not TIFF: the bytes are journaled, and a Retina TIFF is tens of megabytes.
    static func readClipboardImage() -> PastedImageBytes? {
        let pasteboard = NSPasteboard.general
        guard let image = pasteboard.readObjects(forClasses: [NSImage.self], options: nil)?.first as? NSImage
        else { return nil }
        let png = pasteboard.data(forType: .png)
            ?? image.tiffRepresentation
                .flatMap(NSBitmapImageRep.init(data:))?
                .representation(using: .png, properties: [:])
        guard let data = png else { return nil }
        return PastedImageBytes(data: data, filename: "Pasted image", size: BoardSize(image.size))
    }

    static func readClipboardDocument() -> URL? {
        let pasteboard = NSPasteboard.general
        guard (pasteboard.types ?? []).contains(.fileURL) else { return nil }
        return pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])?
            .compactMap { $0 as? URL }
            .first { $0.pathExtension.lowercased() == "pdf" }
    }

    static func readImageFile(at url: URL) -> PastedImageBytes? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url), let image = NSImage(data: data) else { return nil }
        return PastedImageBytes(data: data, filename: url.lastPathComponent, size: BoardSize(image.size))
    }

    static func copyToClipboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    static func askAutomaticInstall() -> CompletionDetectionToggle.InstallChoice {
        let alert = NSAlert()
        alert.messageText = "Let Bicycle edit ~/.claude/settings.json?"
        alert.informativeText = """
            Bicycle will add one Stop hook and back the file up first.

            It cannot fully protect against another program writing to that file \
            at the same moment — Claude Code and editors do not coordinate through \
            any lock. If that happens, their change can be lost.

            You can instead paste the hook in yourself, and Bicycle will never \
            open the file.
            """
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Let Bicycle edit it")
        alert.addButton(withTitle: "I'll edit it myself")
        alert.addButton(withTitle: "Cancel")

        switch alert.runModal() {
        case .alertFirstButtonReturn: return .automatic
        case .alertSecondButtonReturn: return .manual
        default: return .cancel
        }
    }

    /// Overwrites of settings.json are not provably safe, so every one is recoverable from here.
    static func revealSettingsBackups() {
        let backups = StopHookInstaller.settingsBackups()
        NSWorkspace.shared.selectFile(backups.first?.path,
                                      inFileViewerRootedAtPath: SupportDirectories.supportDirectory.path)
    }

    static func revealSupportDirectory() {
        NSWorkspace.shared.selectFile(
            StopHookInstaller.eventsDirectory.path,
            inFileViewerRootedAtPath: SupportDirectories.supportDirectory.path
        )
    }
}
