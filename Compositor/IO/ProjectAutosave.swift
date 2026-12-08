import AppKit

/// A single folder grant serves every untitled project, across launches.
@MainActor
final class ProjectAutosave {
    static let shared = ProjectAutosave()
    let defaults: UserDefaults
    let recoveryDirectory: URL
    var chooseDirectory: (() async -> URL?)?
    private var declinedThisSession = false
    var notifyFailure: ((Error) async -> Void)?
    var notifyRecovery: ((URL) async -> Void)?
    var enabled: Bool { defaults.object(forKey: "autosaveOnExit") as? Bool ?? true }

    init(defaults: UserDefaults = .standard, recoveryDirectory: URL? = nil) {
        self.defaults = defaults
        self.recoveryDirectory = recoveryDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Compositor/Recovered Projects", isDirectory: true)
    }

    func directory(window: NSWindow?, forcePicker: Bool = false) async -> URL? {
        if let chooseDirectory { return await chooseDirectory() }
        if !forcePicker, declinedThisSession { return nil }
        if !forcePicker, let url = restoredDirectory() { return url }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.title = "Allow Autosave in Documents"
        panel.message = "Choose Documents. Unsaved projects will be saved in its Compositor folder. Access is remembered for future launches."
        panel.prompt = "Allow Autosave"
        let home = NSHomeDirectoryForUser(NSUserName()) ?? NSHomeDirectory()
        panel.directoryURL = URL(fileURLWithPath: home).appendingPathComponent("Documents", isDirectory: true)
        let response = if let window { await panel.beginSheetModal(for: window) } else { await panel.begin() }
        guard response == .OK, let url = panel.url else { declinedThisSession = true; return nil }
        declinedThisSession = false
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            defaults.set(try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil), forKey: "autosaveFolderBookmark")
            return url
        } catch { return nil }
    }

    func restoredDirectory() -> URL? {
        if let data = defaults.data(forKey: "autosaveFolderBookmark") {
            do {
                var stale = false
                let url = try URL(resolvingBookmarkData: data, options: [.withSecurityScope], bookmarkDataIsStale: &stale)
                if stale {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    defaults.set(try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil), forKey: "autosaveFolderBookmark")
                }
                return url
            } catch { defaults.removeObject(forKey: "autosaveFolderBookmark") }
        }
        return nil
    }

    /// mkdir is an exclusive reservation: another tab or process cannot claim the same filename.
    func reserve(in directory: URL, name: String) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let base = ProjectController.fileName(name)
        for number in 1...100_000 {
            let suffix = number == 1 ? "" : " \(number)"
            let url = directory.appendingPathComponent(base + suffix + ".comp", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
                return url
            } catch {
                if FileManager.default.fileExists(atPath: url.path) { continue }
                throw error
            }
        }
        throw CocoaError(.fileWriteFileExists)
    }

    func releaseReservation(_ url: URL) {
        // Only remove our still-empty placeholder, never a project that has reached disk.
        if (try? FileManager.default.contentsOfDirectory(atPath: url.path).isEmpty) == true {
            try? FileManager.default.removeItem(at: url)
        }
    }
}
