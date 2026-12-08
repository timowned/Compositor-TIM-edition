import AppKit
import SwiftUI
import Testing
@testable import Compositor

@MainActor
struct CameraRawIntegrationTests {
    private func session() throws -> EditorSession {
        let session = EditorSession()
        session.createDocument(width: 12, height: 8)
        let context = try BrushRaster.context(width: 12, height: 8, mask: false)
        context.setFillColor(CGColor(srgbRed: 0.3, green: 0.5, blue: 0.7, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 12, height: 8))
        context.setFillColor(CGColor(srgbRed: 0.8, green: 0.4, blue: 0.2, alpha: 1))
        context.fill(CGRect(x: 3, y: 2, width: 6, height: 4))
        let image = try #require(context.makeImage())
        session.insert(ImportedImage(image: image, thumbnail: image, name: "Source"))
        return session
    }

    private func settings() -> CameraRawSettings {
        var raw = CameraRawSettings()
        raw.exposure = 0.8
        raw.temperature = 12
        raw.curve.shadows = 14
        raw.mixer.hue[0] = 8
        raw.mixer.points = [CameraRawPointColor(hue: 20, saturation: 0.5, luminance: 0.5, hueShift: 8)]
        raw.grading.midtones = CameraRawGradeWheel(hue: 40, saturation: 12, luminance: 2)
        raw.detail.sharpenAmount = 18
        raw.optics.distortion = 4
        raw.geometry.rotate = 2
        raw.calibration.redHue = 6
        raw.grainAmount = 8
        return raw.normalized
    }

    @Test func completeSettingsRoundTripAndRenderAsASmartFilter() throws {
        let raw = settings()
        #expect(try JSONDecoder().decode(CameraRawSettings.self, from: JSONEncoder().encode(raw)) == raw)
        var adjustment = LayerAdjustment(kind: .cameraRaw)
        adjustment.cameraRaw = raw
        adjustment.resolvedNoiseSeed = 42
        let filter = SmartFilter(adjustment: adjustment)
        #expect(filter.isValid)
        let input = try #require(session().activeLayer?.asset?.image)
        let result = try SmartFilterRenderer.render(image: input, filters: [filter])
        let expected = try raw.apply(input, seed: 42)
        #expect(try AdjustmentLayerTests().pixels(result) == AdjustmentLayerTests().pixels(expected))
        #expect(result.width == input.width && result.height == input.height)
        #expect(try SmartFilterRenderer.render(image: input, filters: [SmartFilter(adjustment: adjustment, enabled: false)]) === input)
    }

    @Test func tabEditsImmediatelyAndRetainsEachLayersSettings() async throws {
        let session = try session()
        let layerID = try #require(session.activeLayerID)
        let source = try #require(session.activeLayer?.asset)
        session.addSmartFilter(.gaussianBlur)
        await session.commitFilter()
        let blur = try #require(session.activeLayer?.smartFilters.first)
        let count = session.history.undoCount
        session.showCameraRawTab()
        #expect(session.showsCameraRawTab && !session.showsAdjustmentTab)
        #expect(session.activeLayer?.smartFilters == [blur])
        #expect(session.history.undoCount == count)
        var value = try #require(session.filterEdit).settings
        value.cameraRaw = settings()
        session.updateFilter(value, preview: true)
        value.cameraRaw.exposure = 1.2
        session.updateFilter(value, preview: true)
        #expect(session.history.undoCount == count + 1)
        #expect(session.activeLayer?.smartFilters.last?.adjustment.cameraRaw == value.cameraRaw)
        #expect(session.activeLayer?.asset?.image === source.image)
        #expect(session.activeLayer?.smartFilters.first == blur)
        #expect(session.canUndo)
        session.undo()
        #expect(session.activeLayer?.smartFilters == [blur])
        #expect(session.filterEdit?.settings.cameraRaw.isIdentity == true)
        session.redo()
        #expect(session.filterEdit?.settings.cameraRaw == value.cameraRaw)
        #expect(await session.prepareForAdjustmentNavigation())
        session.insert(ImportedImage(image: source.image, thumbnail: source.image, name: "Second"))
        let second = try #require(session.activeLayerID)
        session.showCameraRawTab()
        #expect(session.filterEdit?.settings.cameraRaw.isIdentity == true)
        var other = try #require(session.filterEdit).settings
        other.cameraRaw.exposure = -0.5
        session.updateFilter(other, preview: true)
        session.selectLayer(layerID)
        while session.adjustmentNavigationPending { await Task.yield() }
        #expect(session.activeLayerID == layerID)
        session.showCameraRawTab()
        #expect(session.filterEdit?.settings.cameraRaw == value.cameraRaw)
        #expect(session.document?.layers.first(where: { $0.id == second })?.smartFilters.last?.adjustment.cameraRaw.exposure == -0.5)
        session.cancelFilter()
        #expect(session.activeLayer?.smartFilters.last?.adjustment.cameraRaw == value.cameraRaw)
    }

    @Test func savingWhileTabIsOpenKeepsEditingAndPersistsSettings() async throws {
        let session = try session()
        session.showCameraRawTab()
        let edit = try #require(session.filterEdit)
        var value = edit.settings
        value.cameraRaw.exposure = 0.75
        session.updateFilter(value, preview: true)
        #expect(session.canStartProjectOperation)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".comp")
        defer { try? FileManager.default.removeItem(at: url) }
        session.projectURL = url
        let controller = ProjectController(session: session)
        #expect(controller.canStart)
        #expect(await controller.save())
        #expect(session.filterEdit === edit)
        #expect(!session.isModified)
        let reopened = try await ProjectStore.shared.load(from: url)
        #expect(reopened.manifest.layers.first?.smartFilters?.last?.adjustment.cameraRaw.exposure == 0.75)
        session.invalidateAdjustmentEditors()
    }

    @Test func projectTabsResolveCameraRawWithoutDiscardingOrLeakingSettings() async throws {
        let workspace = ProjectWorkspace()
        let first = workspace.current
        let second = workspace.addTab(reuseEmpty: false)
        workspace.select(first.id)
        let fixture = try session()
        first.session.document = fixture.document
        first.session.activeLayerID = fixture.activeLayerID
        first.session.showCameraRawTab()
        var settings = try #require(first.session.filterEdit).settings
        settings.cameraRaw.exposure = 1
        first.session.updateFilter(settings, preview: true)
        #expect(workspace.canSwitch)
        workspace.select(second.id)
        while first.session.adjustmentNavigationPending { await Task.yield() }
        #expect(workspace.selectedID == second.id)
        #expect(first.session.filterEdit == nil)
        #expect(second.session.filterEdit == nil)
        #expect(first.session.activeLayer?.smartFilters.last?.adjustment.cameraRaw.exposure == 1)
        workspace.select(first.id)
        first.session.showCameraRawTab()
        #expect(first.session.filterEdit?.settings.cameraRaw.exposure == 1)
        first.session.invalidateAdjustmentEditors()
    }

    @Test func adjustmentUsesTheDockedLifecycleAndReopensSavedValues() async throws {
        let session = try session()
        session.addAdjustment(.cameraRaw)
        let id = try #require(session.activeLayerID)
        await session.beginAdjustmentEditing(id)
        #expect(session.isPersistentAdjustmentEditing)
        var value = try #require(session.filterEdit).settings
        value.cameraRaw = settings()
        session.updateFilter(value, preview: true)
        #expect(session.activeLayer?.adjustment?.cameraRaw == value.cameraRaw)
        #expect(await session.prepareForAdjustmentNavigation())
        #expect(session.filterEdit == nil && session.adjustmentEditingID == nil)
        session.requestAdjustmentEditing(id)
        await session.beginAdjustmentEditing(id)
        #expect(session.filterEdit?.settings.cameraRaw == value.cameraRaw)
        session.invalidateAdjustmentEditors()
    }

    @Test func projectPreservesCameraRawStackAndRejectsOldFormat() async throws {
        let session = try session()
        session.addSmartFilter(.cameraRaw)
        var value = try #require(session.filterEdit).settings
        value.cameraRaw = settings()
        session.updateFilter(value, preview: true)
        await session.commitFilter()
        session.addAdjustment(.cameraRaw)
        let id = try #require(session.activeLayerID)
        await session.beginAdjustmentEditing(id)
        session.updateFilter(value, preview: true)
        let snapshot = try #require(session.projectSnapshot())
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("CameraRaw-\(UUID()).comp")
        defer { try? FileManager.default.removeItem(at: url) }
        try await ProjectStore.shared.save(snapshot, to: url)
        let loaded = try await ProjectStore.shared.load(from: url)
        #expect(loaded.manifest.layers.first?.smartFilters == snapshot.manifest.layers.first?.smartFilters)
        #expect(loaded.manifest.layers.last?.adjustment?.cameraRaw == value.cameraRaw)
        #expect(loaded.images.count == 1)
        var manifest = snapshot.manifest
        manifest.version = 24
        do {
            try await ProjectStore.shared.save(ProjectSnapshot(manifest: manifest, images: snapshot.images), to: url)
            Issue.record("Camera Raw metadata must require format 25")
        } catch ProjectError.invalid {}
        session.invalidateAdjustmentEditors()
    }

    @Test(arguments: [261.0, 372.0])
    func dockedControlsFitSidebar(_ width: Double) throws {
        let session = try session()
        session.addSmartFilter(.cameraRaw)
        let host = NSHostingView(rootView: FilterSheet(session: session, docked: true).frame(width: width))
        #expect(host.fittingSize.width <= width)
        #expect(host.fittingSize.height > 300)
        session.cancelFilter()
    }
}
