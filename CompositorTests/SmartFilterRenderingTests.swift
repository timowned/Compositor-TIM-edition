import AppKit
import CoreImage
import Testing
@testable import Compositor

@MainActor struct SmartFilterRenderingTests {
    private func source() throws -> CGImage {
        let context = try BrushRaster.context(width: 33, height: 33, mask: false)
        context.setFillColor(CGColor(srgbRed: 0.3, green: 0.5, blue: 0.7, alpha: 1))
        context.fill(CGRect(x: 7, y: 7, width: 19, height: 19))
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 14, y: 12, width: 3, height: 9))
        return try #require(context.makeImage())
    }

    private func bytes(_ image: CGImage) throws -> [UInt8] {
        let context = try BrushRaster.copy(image)
        return Array(UnsafeBufferPointer(start: try #require(context.data).assumingMemoryBound(to: UInt8.self),
                                        count: context.bytesPerRow * context.height))
    }

    private func stack() -> [SmartFilter] {
        var blur = LayerAdjustment(kind: .gaussianBlur)
        blur.gaussianRadius = 2
        var noise = LayerAdjustment(kind: .addNoise)
        noise.resolvedNoiseAmount = 70
        noise.resolvedNoiseSeed = 837
        return [SmartFilter(adjustment: blur), SmartFilter(adjustment: noise)]
    }

    @Test func orderedRenderingCachesExactStackWithoutChangingSource() throws {
        let image = try source(), original = try bytes(image), filters = stack()
        let result = try SmartFilterRenderer.render(image: image, filters: filters)
        let direct = try filters[1].adjustment.apply(filters[0].adjustment.apply(image))
        #expect(try bytes(result) == bytes(direct))
        #expect(result.width == image.width && result.height == image.height)
        #expect(try bytes(image) == original)
        #expect(try SmartFilterRenderer.render(image: image, filters: filters) === result)

        let reordered = try SmartFilterRenderer.render(image: image, filters: Array(filters.reversed()))
        #expect(try bytes(reordered) != bytes(result))
        var changed = filters
        changed[1].adjustment.resolvedNoiseSeed += 1
        #expect(try bytes(SmartFilterRenderer.render(image: image, filters: changed)) != bytes(result))
        changed = filters
        changed[0].enabled = false
        #expect(try bytes(SmartFilterRenderer.render(image: image, filters: changed)) == bytes(filters[1].adjustment.apply(image)))
        for index in changed.indices { changed[index].enabled = false }
        #expect(try SmartFilterRenderer.render(image: image, filters: changed) === image)
        #expect(try SmartFilterRenderer.render(image: image, filters: []) === image)
    }

    @Test func replacedSparseRasterInvalidatesFilterCache() throws {
        let image = try source(), filters = stack()
        let original = try SmartFilterRenderer.render(image: image, filters: filters)
        let patch = try BrushRaster.context(width: 33, height: 33, mask: false)
        patch.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        patch.fill(CGRect(x: 0, y: 0, width: 33, height: 33))
        let raster = RasterSnapshot(width: 33, height: 33, base: image,
            baseRect: CGRect(x: 0, y: 0, width: 33, height: 33),
            patches: [BrushPatch(rect: CGRect(x: 0, y: 0, width: 33, height: 33), image: try #require(patch.makeImage()))])
        let changed = try SmartFilterRenderer.render(image: raster.makeImage(), filters: filters)
        #expect(try bytes(changed) != bytes(original))
    }

    @Test func nativeDepthIsKeptAndPrecisionHasItsOwnCacheEntry() throws {
        let image = try source(), filters = [stack()[0]]
        let eight = try SmartFilterRenderer.render(image: image, filters: filters)
        let wide = try SmartFilterRenderer.render(image: image, filters: filters, sixteenBit: true)
        #expect(eight.bitsPerComponent == 8 && wide.bitsPerComponent == 16)
        #expect(eight !== wide)
        let deep = try DeepLayer.image(image)
        let native = try SmartFilterRenderer.render(image: deep, filters: filters)
        #expect(native.bitsPerComponent == 16)
        #expect(try SmartFilterRenderer.render(image: deep, filters: filters) === native)
    }

    @Test func masksClippingEffectsAndLiveCompositeMatchFilteringBeforeCompositing() async throws {
        let session = EditorSession()
        session.createDocument(width: 33, height: 33)
        let image = try source()
        session.insert(ImportedImage(image: image, thumbnail: image, name: "Clipping base"))
        session.insert(ImportedImage(image: image, thumbnail: image, name: "Filtered"))
        let id = try #require(session.activeLayerID)
        session.toggleClippingMask(id)
        session.document?.layers[0].smartFilters = [stack()[0]]
        session.document?.layers[1].smartFilters = stack()
        session.document?.layers[1].opacity = 0.7
        session.document?.layers[1].blendMode = .multiply
        session.document?.layers[1].effects = LayerEffects(stroke: StrokeEffect(size: 2, red: 1, green: 0, blue: 0))
        let mask = try BrushRaster.context(width: 33, height: 33, mask: true)
        mask.setFillColor(gray: 1, alpha: 1)
        mask.fill(CGRect(x: 0, y: 0, width: 17, height: 33))
        session.document?.layers[1].mask = LayerMask(asset: try LayerMask.asset(from: #require(mask.makeImage())))
        for index in 0..<2 { session.document?.layers[index].transform.sampling = .nearest }
        let snapshot = try #require(session.projectSnapshot())
        let actual = try await ImageExporter.shared.render(snapshot).image
        var expectedManifest = snapshot.manifest, baked = snapshot.images
        for index in expectedManifest.layers.indices {
            let record = expectedManifest.layers[index]
            let source = try #require(baked[record.id])
            let filtered = try SmartFilterRenderer.render(image: source.image, filters: record.smartFilters ?? [])
            baked[record.id] = ImportedImage(image: filtered, thumbnail: filtered, name: source.name)
            expectedManifest.layers[index].smartFilters = nil
        }
        let expected = try await ImageExporter.shared.render(ProjectSnapshot(manifest: expectedManifest, images: baked, masks: snapshot.masks)).image
        #expect(try bytes(actual) == bytes(expected))
        let live = try BrushRaster.context(width: 33, height: 33, mask: false)
        session.drawLiveComposite(try #require(session.document), in: live)
        #expect(try bytes(#require(live.makeImage())) == bytes(actual))
        #expect(snapshot.images[id]?.image === image)
        #expect(session.document?.layers[1].asset?.image === image)
    }

    @Test func invalidFilterFailsExportInsteadOfExportingOriginal() async throws {
        let image = try source(), id = UUID()
        var invalid = LayerAdjustment(kind: .gaussianBlur)
        invalid.gaussianRadius = .nan
        var record = ProjectLayerRecord(id: id, name: "Invalid", isVisible: true,
            transform: LayerTransform(origin: .zero, size: CGSize(width: 33, height: 33)), imageFile: "\(id).png")
        record.smartFilters = [SmartFilter(adjustment: invalid)]
        let snapshot = ProjectSnapshot(manifest: ProjectManifest(documentID: UUID(), width: 33, height: 33,
            activeLayerID: id, layers: [record]), images: [id: ImportedImage(image: image, thumbnail: image, name: "Original")])
        await #expect(throws: SmartFilterRenderError.self) { try await ImageExporter.shared.render(snapshot) }
    }

    @Test func bakingFilteredClippingSourceAndTargetKeepsAppearanceWhenDeletedOrCopied() async throws {
        let workspace = ProjectWorkspace(), originalTab = workspace.current
        let session = originalTab.session
        session.createDocument(width: 33, height: 33)
        let opaque = try BrushRaster.context(width: 33, height: 33, mask: false)
        opaque.setFillColor(CGColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1))
        opaque.fill(CGRect(x: 0, y: 0, width: 33, height: 33))
        let targetImage = try #require(opaque.makeImage())
        session.insert(ImportedImage(image: targetImage, thumbnail: targetImage, name: "Target"))
        let targetID = try #require(session.activeLayerID)
        let sourceImage = try source()
        session.insert(ImportedImage(image: sourceImage, thumbnail: sourceImage, name: "Hidden filtered source"))
        let sourceID = try #require(session.activeLayerID)
        session.document?.layers[1].isVisible = false
        session.document?.layers[1].smartFilters = [stack()[0]]
        session.document?.layers[0].smartFilters = Array(stack().reversed())
        #expect(session.linkMask(source: sourceID, target: targetID))
        for index in 0..<2 { session.document?.layers[index].transform.sampling = .nearest }
        let snapshot = try #require(session.projectSnapshot())
        let before = try await ImageExporter.shared.render(snapshot).image
        let baked = try #require(try LiveMaskBaker.bake(snapshot, target: targetID))
        // Blur gives the dependency soft alpha outside the original square.
        let alpha = try bytes(baked.image)
        #expect(alpha[(16 * 33 + 5) * 4 + 3] > 0)
        session.finishDeletingLayer(sourceID, baked: [targetID: baked])
        #expect(session.document?.layers[0].smartFilters.isEmpty == true)
        #expect(session.document?.layers[0].maskSourceID == nil)
        let after = try await ImageExporter.shared.render(#require(session.projectSnapshot())).image
        #expect(try bytes(after) == bytes(before))
        session.undo()
        #expect(session.document?.layers[0].smartFilters.count == 2)
        #expect(session.document?.layers[1].asset?.image === sourceImage)

        await workspace.copyLayer(targetID, into: nil)
        let copied = workspace.current.session
        #expect(workspace.current.id != originalTab.id)
        #expect(copied.document?.layers.first?.smartFilters.isEmpty == true)
        #expect(copied.document?.layers.first?.maskSourceID == nil)
        let transferred = try await ImageExporter.shared.render(#require(copied.projectSnapshot())).image
        #expect(try bytes(transferred) == bytes(before))
        #expect(session.document?.layers[0].asset?.image === targetImage)
        #expect(session.document?.layers[0].smartFilters.count == 2)
    }

    @Test func transformedWarpPreviewFiltersInTheSameLayerGridAsCommit() throws {
        let session = EditorSession()
        session.createDocument(width: 80, height: 80)
        let image = try source()
        session.insert(ImportedImage(image: image, thumbnail: image, name: "Quarter scale"))
        session.document?.layers[0].transform = LayerTransform(origin: CGPoint(x: 30, y: 30),
            size: CGSize(width: 8.25, height: 8.25), rotation: 23, sampling: .nearest)
        session.document?.layers[0].smartFilters = [stack()[0]]
        let layer = try #require(session.activeLayer)
        var settings = BrushSettings()
        settings.diameter = 4
        let warp = try WarpStroke(layer: layer, image: image, transform: layer.transform,
            canvas: CGSize(width: 80, height: 80), mode: .smudge, settings: settings, useGPU: false)
        // Before the pointer moves, starting a stroke keeps the layer's blur unchanged.
        let pending = try session.makeWarpRasterEdit(warp, result: #require(warp.image), layer: layer).paintSnapshot()
        #expect(pending.asset.image.width == image.width && pending.asset.image.height == image.height)
        #expect(abs(pending.transform.origin.x - layer.transform.origin.x) < 0.0001)
        #expect(abs(pending.transform.origin.y - layer.transform.origin.y) < 0.0001)
        #expect(pending.transform.size == layer.transform.size && pending.transform.rotation == layer.transform.rotation)
        let filtered = try SmartFilterRenderer.render(image: pending.asset.image, filters: layer.smartFilters)
        #expect(try bytes(filtered) == bytes(SmartFilterRenderer.render(image: image, filters: layer.smartFilters)))
        warp.append(CGPoint(x: 33, y: 33))
        warp.append(CGPoint(x: 36, y: 34))
        let liveStroke = try session.makeWarpRasterEdit(warp, result: #require(warp.image), layer: layer)
        let committedStroke = try session.makeWarpRasterEdit(warp, result: #require(warp.image), layer: layer)
        let preview = try liveStroke.paintSnapshot(), committed = try committedStroke.paintSnapshot()
        #expect(preview.transform == committed.transform)
        #expect(try bytes(SmartFilterRenderer.render(image: preview.asset.image, filters: layer.smartFilters))
            == bytes(SmartFilterRenderer.render(image: committed.asset.image, filters: layer.smartFilters)))
        #expect(session.document?.layers[0].asset?.image === image)
    }

    @Test func gaussianPreserveTransparencyMatchesCPUAndGPU() throws {
        let image = try source(), input = CIImage(cgImage: image)
        let original = try bytes(image)
        var adjustment = stack()[0].adjustment
        adjustment.blurPreserveTransparency = true
        for scale: CGFloat in [0.5, 1, 2] {
            let cpu = try bytes(adjustment.apply(image, scale: scale))
            let gpu = try #require(GPUAdjustment.apply(adjustment, to: input, scale: scale, mapping: .identity))
            let output = try #require(PixelAdjust.ciContext.createCGImage(gpu, from: input.extent, format: .RGBA8,
                colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!))
            let actual = try bytes(output)
            #expect((0..<(image.width * image.height)).allSatisfy {
                actual[$0 * 4 + 3] == original[$0 * 4 + 3] && actual[$0 * 4 + 3] == cpu[$0 * 4 + 3]
            })
            #expect(zip(actual, cpu).allSatisfy { abs(Int($0) - Int($1)) <= 2 })
        }
        adjustment.blurPreserveTransparency = false
        let legacy = try #require(GPUAdjustment.apply(adjustment, to: input, scale: 1, mapping: .identity))
        let output = try #require(PixelAdjust.ciContext.createCGImage(legacy, from: input.extent, format: .RGBA8,
            colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!))
        #expect(try bytes(output)[(16 * 33 + 5) * 4 + 3] > 0)
    }
}
