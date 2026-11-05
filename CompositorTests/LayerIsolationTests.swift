import AppKit
import Testing
@testable import Compositor

@MainActor struct LayerIsolationTests {
    private func fixture() throws -> (EditorSession, UUID, UUID, UUID, UUID, UUID) {
        let session = EditorSession()
        session.createDocument(width: 4, height: 4)
        session.addBlankLayer()
        let outside = try #require(session.activeLayerID)
        session.selectLayer(nil)
        session.addGroup()
        let outer = try #require(session.activeLayerID)
        session.addGroup()
        let inner = try #require(session.activeLayerID)
        session.addBlankLayer()
        let child = try #require(session.activeLayerID)
        session.addBlankLayer()
        let hidden = try #require(session.activeLayerID)
        session.toggleLayerVisibility(hidden)
        session.toggleLayerVisibility(outer)
        return (session, outside, outer, inner, child, hidden)
    }
    private func visibility(_ session: EditorSession) -> [UUID: Bool] {
        Dictionary(uniqueKeysWithValues: (session.document?.layers ?? []).map { ($0.id, $0.isVisible) })
    }
    @Test func nestedLayerIsolationShowsOnlyTargetAndAncestorsThenRestoresEveryEye() throws {
        let (session, outside, outer, inner, child, hidden) = try fixture()
        let original = visibility(session)
        let selected = session.selectedLayerIDs
        let before = session.history.undoCount
        session.toggleLayerIsolation(child)
        #expect(visibility(session) == [outside: false, outer: true, inner: true, child: true, hidden: false])
        #expect(session.document?.effectiveVisibleIDs == [outer, inner, child])
        #expect(session.selectedLayerIDs == selected)
        #expect(session.history.undoCount == before + 1)
        session.toggleLayerIsolation(child)
        #expect(visibility(session) == original)
        #expect(session.history.undoCount == before + 2)
        session.undo()
        #expect(visibility(session)[outside] == false)
        session.undo()
        #expect(visibility(session) == original)
        session.redo()
        session.toggleLayerIsolation(child)
        #expect(visibility(session) == original)
    }
    @Test func isolatingFolderPreservesChildEyesAndSwitchingTargetKeepsOriginalSnapshot() throws {
        let (session, outside, outer, inner, child, hidden) = try fixture()
        let original = visibility(session)
        session.toggleLayerIsolation(inner)
        #expect(visibility(session) == [outside: false, outer: true, inner: true, child: true, hidden: false])
        session.toggleLayerIsolation(hidden)
        #expect(visibility(session) == [outside: false, outer: true, inner: true, child: false, hidden: true])
        session.toggleLayerIsolation(hidden)
        #expect(visibility(session) == original)
    }
    @Test func undoingIsolationTargetSwitchRestoresTheOriginalSnapshotToo() throws {
        let (session, outside, _, _, child, hidden) = try fixture()
        let original = visibility(session)
        session.toggleLayerIsolation(child)
        session.toggleLayerIsolation(hidden)
        session.undo()
        session.toggleLayerIsolation(child)
        #expect(visibility(session) == original)
        session.undo()
        session.redo()
        #expect(visibility(session) == original)
        session.undo()
        session.redo()
        session.toggleLayerIsolation(outside)
        session.toggleLayerIsolation(outside)
        #expect(visibility(session) == original)
    }
    @Test func explicitVisibilityEditsInvalidateIsolationInsteadOfRestoringStaleEyes() throws {
        let (session, outside, _, _, child, _) = try fixture()
        session.toggleLayerIsolation(child)
        session.toggleLayerVisibility(outside)
        let edited = visibility(session)
        session.toggleLayerIsolation(child)
        #expect(visibility(session)[outside] == false)
        session.toggleLayerIsolation(child)
        #expect(visibility(session) == edited)
        session.toggleLayerIsolation(child)
        _ = session.beginVisibilitySwipe(outside)
        session.endVisibilitySwipe()
        let swiped = visibility(session)
        session.toggleLayerIsolation(child)
        session.toggleLayerIsolation(child)
        #expect(visibility(session) == swiped)
        session.toggleLayerIsolation(child)
        session.selectLayer(outside)
        session.toggleSelectedLayersVisibility()
        let menuEdited = visibility(session)
        session.toggleLayerIsolation(child)
        session.toggleLayerIsolation(child)
        #expect(visibility(session) == menuEdited)
    }
    @Test func reopeningSameDocumentDiscardsTemporaryIsolationSnapshot() throws {
        let (session, _, _, _, child, _) = try fixture()
        session.toggleLayerIsolation(child)
        let isolated = visibility(session)
        let snapshot = try #require(session.projectSnapshot())
        session.installProject(snapshot, from: URL(fileURLWithPath: "/tmp/Isolation.comp"))
        session.toggleLayerIsolation(child)
        #expect(visibility(session) == isolated)
    }
    @Test func switchingDocumentsNeverRestoresAnotherDocumentsIsolation() throws {
        let (session, _, _, _, child, _) = try fixture()
        session.toggleLayerIsolation(child)
        session.createDocument(width: 8, height: 8)
        session.addBlankLayer()
        let newLayer = try #require(session.activeLayerID)
        session.toggleLayerIsolation(newLayer)
        session.toggleLayerIsolation(newLayer)
        #expect(session.document?.layers.count == 1)
        #expect(session.activeLayer?.isVisible == true)
    }
}
