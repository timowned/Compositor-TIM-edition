import AppKit
import Testing
@testable import Compositor

@MainActor struct SmartFilterTests {
    private func pixels(_ image: CGImage) throws -> Data {
        let context = try BrushRaster.context(width: image.width, height: image.height, mask: false)
        BrushRaster.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height), mask: false, context: context)
        return Data(bytes: try #require(context.data), count: context.bytesPerRow * image.height)
    }

    private func session() throws -> EditorSession {
        let s = EditorSession()
        s.createDocument(width: 3, height: 3)
        let context = try BrushRaster.context(width: 3, height: 3, mask: false)
        context.setFillColor(CGColor(red: 0.3, green: 0.6, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 3, height: 3))
        let image = try #require(context.makeImage())
        s.insert(ImportedImage(image: image, thumbnail: image, name: "Source"))
        s.history.reset()
        return s
    }

    @Test func createSmartFilterInitializesEmptyStackAndPersistsWithoutChangingPixels() async throws {
        let s = try session()
        let source = try #require(s.activeLayer?.asset?.image)
        #expect(s.canCreateSmartFilter)
        s.createSmartFilter()
        #expect(s.activeLayer?.hasSmartFilters == true)
        #expect(s.activeLayer?.smartFilters.isEmpty == true)
        #expect(s.activeLayer?.asset?.image === source)
        #expect(s.filterEdit == nil && !s.canCreateSmartFilter)
        s.undo()
        #expect(s.activeLayer?.hasSmartFilters == false)
        s.redo()
        let snapshot = try #require(s.projectSnapshot())
        #expect(snapshot.manifest.layers.last?.smartFilters == [])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Smart-empty-\(UUID()).comp")
        defer { try? FileManager.default.removeItem(at: url) }
        try await ProjectStore.shared.save(snapshot, to: url)
        let loaded = try await ProjectStore.shared.load(from: url)
        #expect(loaded.documentLayers.last?.hasSmartFilters == true)
        #expect(loaded.documentLayers.last?.smartFilters.isEmpty == true)
    }

    @Test func applyCancelPreviewAndUndoKeepOriginalPixels() async throws {
        let s = try session()
        let source = try #require(s.activeLayer?.asset?.image)
        let layerID = try #require(s.activeLayerID)
        s.addSmartFilter(.gaussianBlur)
        let edit = try #require(s.filterEdit)
        #expect(edit.layerID != layerID)
        #expect(edit.grownImage == nil && edit.grownTransform == nil && edit.grownMargin == 0)
        #expect(edit.previewSource.width == source.width && edit.previewSource.height == source.height)
        #expect(s.dockedAdjustmentTitle == nil)
        #expect(!s.canStartProjectOperation && !s.canUseHistory && !s.canEditLayers && !s.canInvert)
        var settings = edit.settings
        settings.radius = 8
        s.updateFilter(settings, preview: true)
        #expect(edit.grownImage == nil && edit.grownTransform == nil && edit.grownMargin == 0)
        #expect(s.activeLayer?.smartFilters.first?.adjustment.gaussianRadius == 8)
        #expect(s.history.undoCount == 0)
        s.undo(); s.redo()
        #expect(s.filterEdit === edit && s.smartFilterEditing != nil)
        #expect(s.activeLayer?.smartFilters.first?.adjustment.gaussianRadius == 8)
        s.updateFilter(settings, preview: false)
        #expect(s.activeLayer?.smartFilters.isEmpty == true)
        s.updateFilter(settings, preview: true)
        s.cancelFilter()
        #expect(s.activeLayer?.smartFilters.isEmpty == true)
        #expect(s.history.undoCount == 0)
        s.addSmartFilter(.gaussianBlur)
        s.updateFilter(settings, preview: true)
        await s.commitFilter()
        #expect(s.history.undoCount == 1)
        #expect(s.activeLayer?.smartFilters.first?.adjustment.gaussianRadius == 8)
        #expect(s.activeLayer?.asset?.image === source)
        s.undo()
        #expect(s.activeLayer?.smartFilters.isEmpty == true)
        s.redo()
        #expect(s.activeLayer?.smartFilters.first?.adjustment.gaussianRadius == 8)
        #expect(s.activeLayer?.asset?.image === source)
    }

    @Test func editPreviewOffAppliesDraftAndResetCancelRestoresStack() async throws {
        let s = try session()
        s.addSmartFilter(.addNoise)
        await s.commitFilter()
        let id = try #require(s.activeLayerID)
        let original = try #require(s.activeLayer?.smartFilters.first)
        s.editSmartFilter(layerID: id, filterID: original.id)
        var settings = try #require(s.filterEdit?.settings)
        settings.amount = 31
        s.updateFilter(settings, preview: false)
        #expect(s.activeLayer?.smartFilters == [original])
        await s.commitFilter()
        let applied = try #require(s.activeLayer?.smartFilters.first)
        #expect(applied.adjustment.resolvedNoiseAmount == 31)
        #expect(applied.adjustment.noiseSeed == original.adjustment.noiseSeed)
        s.editSmartFilter(layerID: id, filterID: original.id)
        s.resetSmartFilter()
        s.cancelFilter()
        #expect(s.activeLayer?.smartFilters == [applied])
        s.undo()
        #expect(s.activeLayer?.smartFilters == [original])
    }

    @Test func stackOrderEnabledAndParametersRoundTripWithOriginalAsset() async throws {
        let s = try session()
        let source = try #require(s.activeLayer?.asset?.image)
        let layerID = try #require(s.activeLayerID)
        let kinds: [AdjustmentKind] = [.gaussianBlur, .sharpen, .reduceNoise]
        for kind in kinds { s.addSmartFilter(kind); await s.commitFilter() }
        let filters = try #require(s.activeLayer?.smartFilters)
        s.toggleSmartFilter(layerID: layerID, filterID: filters[1].id)
        #expect(s.activeLayer?.smartFilters[1].enabled == false)
        s.undo(); #expect(s.activeLayer?.smartFilters[1].enabled == true)
        s.redo(); #expect(s.activeLayer?.smartFilters[1].enabled == false)
        s.moveSmartFilter(layerID: layerID, filterID: filters[2].id, to: 0)
        let expected = try #require(s.activeLayer?.smartFilters)
        s.undo(); #expect(s.activeLayer?.smartFilters.map(\.id) == filters.map(\.id))
        s.redo(); #expect(s.activeLayer?.smartFilters == expected)
        let snapshot = try #require(s.projectSnapshot())
        #expect(snapshot.images[layerID]?.image === source)
        #expect(snapshot.manifest.layers.last?.smartFilters == expected)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Smart-\(UUID()).comp")
        defer { try? FileManager.default.removeItem(at: url) }
        try await ProjectStore.shared.save(snapshot, to: url)
        let loaded = try await ProjectStore.shared.load(from: url)
        #expect(loaded.manifest.version == ProjectManifest.current)
        #expect(loaded.documentLayers.last?.smartFilters == expected)
        #expect(try pixels(#require(loaded.images[layerID]?.image)) == pixels(source))
        s.duplicateActiveLayer()
        #expect(s.activeLayer?.smartFilters.map(\.adjustment) == expected.map(\.adjustment))
        #expect(Set(s.activeLayer!.smartFilters.map(\.id)).isDisjoint(with: expected.map(\.id)))
        let copyID = try #require(s.activeLayerID)
        s.deleteSmartFilter(layerID: copyID, filterID: s.activeLayer!.smartFilters[0].id)
        #expect(s.document?.layers.first(where: { $0.id == layerID })?.smartFilters == expected)
    }

    @Test func gaussianPreserveTransparencyPreviewsPersistsAndReopens() async throws {
        let context = try BrushRaster.context(width: 9, height: 9, mask: false)
        context.setFillColor(CGColor(red: 1, green: 0.5, blue: 0.2, alpha: 1))
        context.fill(CGRect(x: 3, y: 3, width: 3, height: 3))
        let source = try #require(context.makeImage())
        let s = EditorSession()
        s.createDocument(width: 9, height: 9)
        s.insert(ImportedImage(image: source, thumbnail: source, name: "Transparency"))
        s.addSmartFilter(.gaussianBlur)
        var settings = try #require(s.filterEdit?.settings)
        settings.radius = 2
        settings.preserveTransparency = true
        s.updateFilter(settings, preview: true)
        let preview = try #require(s.activeLayer?.smartFilters)
        #expect(preview.first?.adjustment.blurPreserveTransparency == true)
        let preserved = try pixels(SmartFilterRenderer.render(image: source, filters: preview))
        let original = try pixels(source)
        for alpha in stride(from: 3, to: original.count, by: 4) { #expect(preserved[alpha] == original[alpha]) }
        var spreading = preview
        spreading[0].adjustment.blurPreserveTransparency = false
        let spread = try pixels(SmartFilterRenderer.render(image: source, filters: spreading))
        #expect(spread != preserved)
        let outsideAlphaIndex = (4 * 9 + 2) * 4 + 3
        let spreadAlpha = spread[outsideAlphaIndex]
        let preservedAlpha = preserved[outsideAlphaIndex]
        #expect(spreadAlpha > preservedAlpha)
        await s.commitFilter()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Smart-alpha-\(UUID()).comp")
        defer { try? FileManager.default.removeItem(at: url) }
        try await ProjectStore.shared.save(#require(s.projectSnapshot()), to: url)
        let loaded = try await ProjectStore.shared.load(from: url)
        let restored = EditorSession()
        restored.installProject(loaded, from: url)
        let layerID = try #require(restored.activeLayerID)
        let filter = try #require(restored.activeLayer?.smartFilters.first)
        #expect(filter.adjustment.blurPreserveTransparency == true)
        #expect(try pixels(SmartFilterRenderer.render(image: #require(loaded.images[layerID]?.image), filters: [filter])) == preserved)
        restored.editSmartFilter(layerID: layerID, filterID: filter.id)
        #expect(restored.filterEdit?.settings.preserveTransparency == true)
        restored.resetSmartFilter()
        #expect(restored.filterEdit?.settings.preserveTransparency == false)
        restored.cancelFilter()
        #expect(restored.activeLayer?.smartFilters.first?.adjustment.blurPreserveTransparency == true)
        let legacy = try JSONDecoder().decode(LayerAdjustment.self, from: JSONEncoder().encode(LayerAdjustment(kind: .gaussianBlur)))
        #expect(legacy.blurPreserveTransparency == nil)
        #expect(try pixels(legacy.apply(source)) != preserved)
    }

    @Test func oldProjectsDefaultToEmptyAndRejectInvalidStacks() async throws {
        let s = try session()
        let snapshot = try #require(s.projectSnapshot())
        let decoded = try JSONDecoder().decode(ProjectManifest.self, from: JSONEncoder().encode(snapshot.manifest))
        #expect(decoded.layers.last?.smartFilters == nil)
        #expect(snapshot.documentLayers.last?.smartFilters.isEmpty == true)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Smart-invalid-\(UUID()).comp")
        defer { try? FileManager.default.removeItem(at: url) }
        let filter = SmartFilter(adjustment: LayerAdjustment(kind: .gaussianBlur))
        var manifest = snapshot.manifest
        manifest.layers[0].smartFilters = [filter, filter]
        await #expect(throws: ProjectError.self) {
            try await ProjectStore.shared.save(ProjectSnapshot(manifest: manifest, images: snapshot.images), to: url)
        }
        manifest.layers[0].smartFilters = [SmartFilter(adjustment: LayerAdjustment(kind: .invert))]
        await #expect(throws: ProjectError.self) {
            try await ProjectStore.shared.save(ProjectSnapshot(manifest: manifest, images: snapshot.images), to: url)
        }
        manifest.layers[0].smartFilters = [filter]
        manifest.version = 21
        await #expect(throws: ProjectError.self) {
            try await ProjectStore.shared.save(ProjectSnapshot(manifest: manifest, images: snapshot.images), to: url)
        }
    }

    @Test func smartFilterSelectionAndEditingLeaveSoloMaskView() async throws {
        let s = try session()
        s.addSmartFilter(.gaussianBlur)
        await s.commitFilter()
        let layerID = try #require(s.activeLayerID)
        let filterID = try #require(s.activeLayer?.smartFilters.first?.id)
        s.document?.layers[0].mask = LayerMask.solid(revealing: true)
        s.toggleMaskAlone(layerID)
        #expect(s.isMaskSelected && s.viewsMaskAlone)
        s.selectSmartFilter(layerID: layerID, filterID: filterID)
        #expect(!s.isMaskSelected && !s.viewsMaskAlone && s.maskAloneLayer == nil)
        s.toggleMaskAlone(layerID)
        #expect(s.isMaskSelected && s.viewsMaskAlone)
        s.editSmartFilter(layerID: layerID, filterID: filterID)
        #expect(s.filterEdit != nil && s.smartFilterEditing != nil)
        #expect(!s.isMaskSelected && !s.viewsMaskAlone && s.maskAloneLayer == nil)
        s.cancelFilter()
    }

    @Test func childEditAndSelectionFlushDockedAdjustmentBeforeNavigating() async throws {
        let s = try session()
        s.addSmartFilter(.gaussianBlur)
        await s.commitFilter()
        let targetID = try #require(s.activeLayerID)
        let filterID = try #require(s.activeLayer?.smartFilters.first?.id)
        let source = try #require(s.activeLayer?.asset)
        s.insert(source)
        let rasterID = try #require(s.activeLayerID)
        s.beginLevels()
        var settings = LevelsSettings()
        settings.ranges[0].outputWhite = 0
        s.updateLevels(settings, preview: true)
        #expect(s.dockedAdjustmentTitle == "Levels")
        s.editSmartFilter(layerID: targetID, filterID: filterID)
        for _ in 0..<500 where s.adjustmentNavigationPending { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!s.adjustmentNavigationPending && s.levels == nil && s.dockedAdjustmentTitle == nil)
        #expect(s.activeLayerID == targetID)
        #expect(s.smartFilterEditing?.layerID == targetID && s.smartFilterEditing?.filterID == filterID)
        #expect(s.filterEdit?.kind == .gaussianBlur)
        let adjusted = try #require(s.document?.layers.first(where: { $0.id == rasterID })?.asset?.image)
        let adjustedPixels = try pixels(adjusted)
        #expect(adjustedPixels[0] == 0)
        s.cancelFilter()
        s.selectLayer(rasterID)
        s.beginHueSaturation()
        s.updateHueSaturation(HueSaturationSettings(lightness: 50), preview: true)
        #expect(s.dockedAdjustmentTitle != nil)
        s.selectSmartFilter(layerID: targetID, filterID: filterID)
        for _ in 0..<500 where s.adjustmentNavigationPending { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!s.adjustmentNavigationPending && s.hueSaturation == nil && s.dockedAdjustmentTitle == nil)
        #expect(s.activeLayerID == targetID)
        #expect(s.selectedSmartFilter == SmartFilterSelection(layerID: targetID, filterID: filterID))
        #expect(s.smartFilterEditing == nil && s.filterEdit == nil)
    }

    @Test func pendingSmartEditBlocksTabSwitch() throws {
        let workspace = ProjectWorkspace()
        let first = workspace.current
        let second = workspace.addTab(reuseEmpty: false)
        workspace.select(first.id)
        let fixture = try session()
        first.session.document = fixture.document
        first.session.activeLayerID = fixture.activeLayerID
        first.session.addSmartFilter(.sharpen)
        #expect(!workspace.canSwitch)
        workspace.select(second.id)
        #expect(workspace.selectedID == first.id)
        #expect(first.session.smartFilterEditing != nil)
        first.session.cancelFilter()
        workspace.select(second.id)
        #expect(workspace.selectedID == second.id)
    }

    @Test func documentReplacementRejectsStaleEditorAndChildDeleteKeepsLayer() async throws {
        let s = try session()
        s.addSmartFilter(.gaussianBlur)
        let stale = try #require(s.filterEdit)
        s.document = CanvasDocument(width: 2, height: 2)
        #expect(s.filterEdit == nil && s.smartFilterEditing == nil)
        s.updateFilter(stale.settings, preview: true)
        await s.commitFilter()
        #expect(s.document?.layers.isEmpty == true)
        let other = try session()
        other.addSmartFilter(.sharpen)
        await other.commitFilter()
        let layerID = try #require(other.activeLayerID)
        let filterID = try #require(other.activeLayer?.smartFilters.first?.id)
        other.selectSmartFilter(layerID: layerID, filterID: filterID)
        other.deleteKeyPressed()
        #expect(other.activeLayer?.smartFilters.isEmpty == true)
        #expect(other.activeLayerID == layerID)
        other.undo()
        #expect(other.activeLayer?.smartFilters.first?.id == filterID)
    }
}
