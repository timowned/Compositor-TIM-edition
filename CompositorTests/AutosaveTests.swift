import AppKit
import Testing
@testable import Compositor

@MainActor struct AutosaveTests {
    private func fixture() throws -> (ProjectWorkspace, ProjectAutosave, URL, UserDefaults) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Autosave-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let defaults = UserDefaults(suiteName: "Autosave-\(UUID())")!
        let service = ProjectAutosave(defaults: defaults, recoveryDirectory: root.appendingPathComponent("Recovery"))
        service.chooseDirectory = { root }
        service.notifyRecovery = { _ in }
        let workspace = ProjectWorkspace()
        workspace.current.controller.autosave = service
        workspace.current.session.createDocument(width: 20, height: 15)
        workspace.current.session.addBlankLayer()
        return (workspace, service, root, defaults)
    }

    @Test func existingProjectSavesOriginalAndReopensWholeSnapshot() async throws {
        let (w, service, root, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let s = w.current.session
        let original = root.appendingPathComponent("Existing.comp")
        try await ProjectStore.shared.save(#require(s.projectSnapshot()), to: original)
        s.projectURL = original
        s.history.markSaved()
        s.addBlankLayer()
        service.chooseDirectory = { Issue.record("Existing projects must not request a folder"); return nil }
        #expect(await w.current.controller.confirmQuit())
        #expect(s.projectURL == original && !s.isModified)
        let loaded = try await ProjectStore.shared.load(from: original)
        #expect(loaded.manifest.layers.count == s.document?.layers.count)
        #expect(loaded.manifest.width == 20 && loaded.manifest.height == 15)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Compositor").path))
    }

    @Test func closingTabsReservesReadableUniqueNamesWithoutReplacingFiles() async throws {
        let (w, service, root, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Compositor")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let existing = folder.appendingPathComponent("Untitled.comp")
        try Data("existing file".utf8).write(to: existing)
        let firstID = w.current.id
        await w.close(firstID)
        #expect(!w.tabs.contains { $0.id == firstID })
        let saved = folder.appendingPathComponent("Untitled 2.comp")
        #expect(try await ProjectStore.shared.load(from: saved).manifest.width == 20)
        #expect(try Data(contentsOf: existing) == Data("existing file".utf8))
        w.current.controller.autosave = service
        w.current.session.createDocument(width: 10, height: 10)
        w.current.session.addBlankLayer()
        #expect(await w.confirmQuit())
        #expect(try await ProjectStore.shared.load(from: folder.appendingPathComponent("Untitled 3.comp")).manifest.width == 10)
    }

    @Test func deniedDocumentsCreatesReopenableContainerRecovery() async throws {
        let (w, service, root, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        service.chooseDirectory = { nil }
        var notified: URL?
        service.notifyRecovery = { notified = $0 }
        #expect(await w.confirmQuit())
        let url = try #require(notified)
        #expect(url.deletingLastPathComponent().path == service.recoveryDirectory.path)
        #expect(try await ProjectStore.shared.load(from: url).manifest.layers.count == w.current.session.document?.layers.count)
    }

    @Test func allTabsFinishSavingBeforeQuitAndUnmodifiedTabsDoNotWrite() async throws {
        let (w, service, root, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = w.current
        let second = w.addTab(reuseEmpty: false)
        second.controller.autosave = service
        second.session.createDocument(width: 30, height: 25)
        second.session.addBlankLayer()
        #expect(await w.confirmQuit())
        for tab in [first, second] {
            let url = try #require(tab.session.projectURL)
            #expect(try await ProjectStore.shared.load(from: url).manifest.documentID == tab.session.document?.id)
            #expect(!tab.session.isModified)
        }
        service.chooseDirectory = { Issue.record("Clean project must not choose a destination"); return nil }
        #expect(await w.confirmQuit())
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Compositor").path).count == 2)
    }

    @Test func failedOriginalWriteCreatesRecoveryAndKeepsOriginalUntouched() async throws {
        let (w, service, root, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let blocked = root.appendingPathComponent("Blocked")
        try Data("original".utf8).write(to: blocked)
        w.current.session.projectURL = blocked.appendingPathComponent("Original.comp")
        var notified = false
        service.notifyRecovery = { _ in notified = true }
        #expect(await w.confirmQuit())
        #expect(notified)
        #expect(try Data(contentsOf: blocked) == Data("original".utf8))
        let url = try #require(w.current.session.projectURL)
        #expect(url.deletingLastPathComponent().path == service.recoveryDirectory.path)
        #expect(try await ProjectStore.shared.load(from: url).manifest.width == 20)
    }

    @Test func failedRecoveryKeepsTabAndDirtyHistory() async throws {
        let (w, _, root, defaults) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let blocked = root.appendingPathComponent("No directory")
        try Data("untouched".utf8).write(to: blocked)
        let service = ProjectAutosave(defaults: defaults, recoveryDirectory: blocked)
        service.chooseDirectory = { nil }
        var reported = false
        service.notifyFailure = { _ in reported = true }
        w.current.controller.autosave = service
        let id = w.current.id
        await w.close(id)
        #expect(reported)
        #expect(w.current.id == id && w.current.session.isModified)
        #expect(w.current.session.projectURL == nil)
        #expect(try Data(contentsOf: blocked) == Data("untouched".utf8))
    }

    @Test func enabledByDefaultAndExclusiveReservations() throws {
        let (_, service, root, defaults) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(service.enabled)
        defaults.set(false, forKey: "autosaveOnExit")
        #expect(!service.enabled)
        let a = try service.reserve(in: root, name: "Untitled")
        let b = try service.reserve(in: root, name: "Untitled")
        #expect(a.lastPathComponent == "Untitled.comp" && b.lastPathComponent == "Untitled 2.comp")
        service.releaseReservation(a)
        #expect(!FileManager.default.fileExists(atPath: a.path))
    }
}
