import AppKit
import Testing
@testable import Compositor

@MainActor struct AdjustmentLayerTests {
    func image(_ color: PaletteColor, alpha: [UInt8] = [255,255,255,255]) throws -> ImportedImage {
        let bytes = alpha.flatMap { a in [UInt8((color.red*CGFloat(a)).rounded()), UInt8((color.green*CGFloat(a)).rounded()), UInt8((color.blue*CGFloat(a)).rounded()), a] }
        let image = try #require(CGImage(width: 2, height: 2, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 8,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
            provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        return ImportedImage(image: image, thumbnail: image, name: "Fixture")
    }
    func pixels(_ image: CGImage) throws -> [UInt8] {
        let ctx = try BrushRaster.context(width: image.width, height: image.height, mask: false)
        BrushRaster.draw(image, in: CGRect(x: 0,y: 0,width: image.width,height: image.height), mask: false, context: ctx)
        return Array(UnsafeBufferPointer(start: ctx.data!.assumingMemoryBound(to: UInt8.self), count: image.width*image.height*4))
    }
    func rendered(_ session: EditorSession) async throws -> [UInt8] {
        try pixels(await ImageExporter.shared.render(#require(session.projectSnapshot())).image)
    }
    func add(_ kind: AdjustmentKind, to s: EditorSession) throws -> UUID {
        s.addAdjustment(kind); s.adjustmentEditingID = nil
        return try #require(s.activeLayerID)
    }
    @Test func globalAdjustmentAffectsBelowButNotAboveAndRemainsLive() async throws {
        let s = EditorSession(); s.createDocument(width: 2,height: 2)
        s.insert(try image(.white))
        let base = try #require(s.activeLayerID)
        let adjustment = try add(.levels, to: s)
        var settings = LayerAdjustment(kind: .levels); settings.levels.ranges[0].outputWhite = 0
        s.updateAdjustment(adjustment, value: settings)
        #expect(try await rendered(s) == [0,0,0,255,0,0,0,255,0,0,0,255,0,0,0,255])
        s.insert(try image(PaletteColor(red: 1,green: 0,blue: 0), alpha: [255,0,0,0]))
        #expect(Array(try await rendered(s).prefix(4)) == [255,0,0,255])
        s.document?.layers[0].asset = try image(PaletteColor(red: 0,green: 0,blue: 1))
        #expect(s.document?.layers[0].id == base)
        #expect(Array(try await rendered(s)[4..<8]) == [0,0,0,255])
        s.selectLayer(adjustment); s.toggleLayerVisibility(adjustment)
        #expect(Array(try await rendered(s)[4..<8]) == [0,0,255,255])
    }
    @Test func clippedCurveChangesOnlyItsBaseAndCopyMergedMatchesExport() async throws {
        let s = EditorSession(); s.createDocument(width: 2,height: 2)
        s.insert(try image(PaletteColor(red: 0,green: 0,blue: 1)))
        s.insert(try image(PaletteColor(red: 0,green: 1,blue: 0), alpha: [255,0,128,0]))
        let adjustment = try add(.curves, to: s)
        var settings = LayerAdjustment(kind: .curves)
        settings.curves.channels[0] = [CurvePoint(x: 0,y: 255),CurvePoint(x: 255,y: 0)]
        s.updateAdjustment(adjustment, value: settings)
        s.toggleClippingMask(adjustment)
        let result = try await rendered(s)
        #expect(Array(result[0..<4]) == [255,0,255,255])
        #expect(Array(result[4..<8]) == [0,0,255,255])
        #expect(try pixels(#require(s.renderMergedPixels()?.image)) == result)
        s.toggleClippingMask(adjustment)
        #expect(Array(try await rendered(s)[4..<8]) == [255,255,0,255])
    }
    @Test func hueOpacityAndMaskPreserveOriginalPixels() async throws {
        let s = EditorSession(); s.createDocument(width: 2,height: 2)
        s.insert(try image(PaletteColor(red: 1,green: 0,blue: 0)))
        let original = s.document?.layers[0].asset?.image
        let id = try add(.hsv, to: s)
        var value = LayerAdjustment(kind: .hsv); value.hue = 120
        s.updateAdjustment(id, value: value)
        let result = try await rendered(s)
        #expect(result[1] > 250 && result[0] < 5 && result[2] < 5)
        s.document?.layers[1].opacity = 0
        #expect(Array(try await rendered(s).prefix(4)) == [255,0,0,255])
        s.document?.layers[1].opacity = 1
        s.document?.layers[1].mask = LayerMask.solid(revealing: false)
        #expect(Array(try await rendered(s).prefix(4)) == [255,0,0,255])
        #expect(s.document?.layers[0].asset?.image === original)
    }
    @Test func adjustmentPersistsDuplicatesAndUndoRestoresSettings() async throws {
        let s = EditorSession(); s.createDocument(width: 2,height: 2)
        s.insert(try image(.white))
        let id = try add(.curves, to: s)
        var value = LayerAdjustment(kind: .curves); value.curves.channels[0].insert(CurvePoint(x: 128,y: 190), at: 1)
        s.beginEdit("Edit Curves"); s.updateAdjustment(id, value: value); s.endEdit()
        s.undo(); #expect(s.activeLayer?.adjustment?.curves == CurvesSettings())
        s.redo(); #expect(s.activeLayer?.adjustment == value)
        s.duplicateActiveLayer(); #expect(s.activeLayer?.adjustment == value)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Adjustment-\(UUID()).comp")
        defer { try? FileManager.default.removeItem(at: url) }
        try await ProjectStore.shared.save(#require(s.projectSnapshot()), to: url)
        let loaded = try await ProjectStore.shared.load(from: url)
        #expect(loaded.manifest.layers.last?.adjustment == value)
        let restored = EditorSession(); restored.installProject(loaded, from: url)
        #expect(try await rendered(restored) == rendered(s))
    }
    @Test func curvesIdentityAndImageCommandPreserveAlpha() async throws {
        let asset = try image(PaletteColor(red: 0.4,green: 0.7,blue: 0.1), alpha: [255,128,32,0])
        #expect(try pixels(CurvesSettings().apply(asset.image)) == pixels(asset.image))
        let s = EditorSession(); s.createDocument(width: 2,height: 2); s.insert(asset)
        s.beginFilter(.curves)
        var settings = FilterSettings(); settings.curves.channels[0] = [CurvePoint(x: 0,y: 255),CurvePoint(x: 255,y: 255)]
        s.updateFilter(settings, preview: true); await s.commitFilter()
        let p = try pixels(#require(s.activeLayer?.asset?.image))
        #expect(p == [255,255,255,255,128,128,128,128,32,32,32,32,0,0,0,0])
        s.undo(); #expect(s.activeLayer?.asset?.image === asset.image)
    }
    @Test func adjustmentBlendAndSoftMaskPreserveCoverage() async throws {
        let s = EditorSession(); s.createDocument(width: 2, height: 2)
        s.insert(try image(PaletteColor(red: 1, green: 0, blue: 0), alpha: [255,128,32,0]))
        let id = try add(.hsv, to: s)
        var value = LayerAdjustment(kind: .hsv); value.hue = 120
        s.updateAdjustment(id, value: value)
        s.setLayerBlendMode(.multiply)
        #expect(try await rendered(s) == [0,0,0,255,0,0,0,128,0,0,0,32,0,0,0,0])
        s.setLayerBlendMode(.normal)
        let gray = try BrushRaster.context(width: 1, height: 1, mask: true)
        gray.data!.assumingMemoryBound(to: UInt8.self)[0] = 128
        s.document?.layers[1].mask = LayerMask(asset: try LayerMask.asset(from: #require(gray.makeImage())))
        let p = try await rendered(s)
        #expect(p[3] == 255 && p[7] == 128 && p[11] == 32 && p[15] == 0)
        #expect(abs(Int(p[0]) - 127) <= 2 && abs(Int(p[1]) - 128) <= 2)
    }
}

@MainActor struct AdjustmentEditorTests {
    /// Invert is the one adjustment with nothing to set: adding it applies straight away rather
    /// than opening an editor, and it inverts what is underneath without touching those pixels.
    @Test func invertAppliesWithoutAnEditor() throws {
        let fixtures = AdjustmentLayerTests()
        let session = EditorSession()
        session.createDocument(width: 2, height: 2)
        session.insert(try fixtures.image(.white))
        session.addAdjustment(.invert)
        #expect(session.adjustmentEditingID == nil, "nothing to edit, so no editor opens")
        let adjustment = try #require(session.activeLayer?.adjustment)
        #expect(adjustment.kind == .invert)
        #expect(!adjustment.kind.isEditable)

        let context = try BrushRaster.context(width: 2, height: 2, mask: false)
        context.setFillColor(CGColor(srgbRed: 0.2, green: 0.4, blue: 0.6, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        let source = try #require(context.makeImage())
        let inverted = try adjustment.apply(source)
        let before = try pixel(of: source), after = try pixel(of: inverted)
        #expect(abs(Int(before.r) + Int(after.r) - 255) <= 1)
        #expect(abs(Int(before.g) + Int(after.g) - 255) <= 1)
        #expect(abs(Int(before.b) + Int(after.b) - 255) <= 1)
        #expect(after.a == before.a, "transparency is left alone")
    }

    private func pixel(of image: CGImage) throws -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        var px = [UInt8](repeating: 0, count: 4)
        try px.withUnsafeMutableBytes { buf in
            let ctx = try BrushRaster.context(width: 1, height: 1, mask: false)
            BrushRaster.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1), mask: false, context: ctx)
            let data = ctx.data!.assumingMemoryBound(to: UInt8.self)
            for i in 0..<4 { buf[i] = data[i] }
        }
        return (px[0], px[1], px[2], px[3])
    }

    // Invert has no settings and so no editor; it is covered on its own.
    @Test(arguments: AdjustmentKind.allCases.filter(\.isEditable))
    func sharedEditorsKeepPixelsDynamicAndPersistDockedChanges(_ kind: AdjustmentKind) async throws {
        let fixtures = AdjustmentLayerTests()
        let session = EditorSession()
        session.createDocument(width: 2, height: 2)
        let asset = try fixtures.image(.white)
        session.insert(asset)
        let baseID = try #require(session.activeLayerID)
        session.addAdjustment(kind)
        let id = try #require(session.adjustmentEditingID)
        // As created: a Gradient Map takes the palette's colors and a Grain layer its own pattern.
        let created = try #require(session.activeLayer?.adjustment)
        await session.beginAdjustmentEditing(id)
        #expect(session.adjustmentOriginal?.kind == kind)
        #expect(!session.showsBusy)
        switch kind {
        case .invert: return   // filtered out above: no editor to share
        case .cameraRaw:
            var settings = try #require(session.filterEdit).settings
            settings.cameraRaw.exposure = 1
            session.updateFilter(settings, preview: true)
            await session.commitFilter()
        case .colorFill:
            session.setColorFill(.white, layerID: id, documentID: session.document?.id)
            _ = session.finishAdjustmentEditing(commit: true)
        case .levels:
            let edit = try #require(session.levels)
            await edit.histogramTask?.value
            #expect(edit.histogramReady)
            #expect(edit.histogram[0][255] == 4)
            var settings = edit.settings
            settings.ranges[0].outputWhite = 0
            session.updateLevels(settings, preview: true)
            #expect(session.activeLayer?.adjustment?.levels == settings)
            session.updateLevels(settings, preview: false)
            #expect(session.activeLayer?.adjustment?.levels == settings)
            await session.commitLevels()
        case .curves:
            var settings = try #require(session.filterEdit).settings
            settings.curves.channels[0] = [CurvePoint(x: 0, y: 0), CurvePoint(x: 255, y: 0)]
            session.updateFilter(settings, preview: true)
            #expect(session.activeLayer?.adjustment?.curves == settings.curves)
            await session.commitFilter()
        case .exposure, .gradientMap, .grain, .blackWhite, .colorBalance, .gaussianBlur, .motionBlur, .addNoise,
             .progressiveBlur, .bloomGlow, .rgbSplit, .vignette, .lensEffects, .tonalContrast, .sharpen, .reduceNoise:
            #expect(session.filterEdit?.kind == kind.filterKind)
            var settings = try #require(session.filterEdit).settings
            switch kind {
            case .blackWhite: settings.blackWhite.reds = 100
            case .colorBalance: settings.colorBalance.midCyanRed = 50
            case .exposure: settings.exposure.exposure = 1
            case .gradientMap: settings.gradientMap.reversed = true
            case .gaussianBlur: settings.radius = 24
            case .motionBlur: settings.angle = 35; settings.distance = 48
            case .addNoise: settings.amount = 35; settings.gaussian = true; settings.monochromatic = true
            case .progressiveBlur: settings.progressiveTo = 30; settings.progressiveRadial = true
            case .bloomGlow: settings.bloomAmount = 70; settings.bloomRadius = 10
            case .rgbSplit: settings.rgbSplitDistance = 20; settings.rgbSplitBlur = 40; settings.rgbSplitRadial = true
            case .vignette: settings.vignetteAmount = 70; settings.vignetteRoundness = -40
            case .tonalContrast: settings.tonalAmount = 80; settings.tonalRadius = 30
            case .lensEffects: settings.lens.effect = .bokeh; settings.lens.bokehShape = .hexagon
            case .sharpen: settings.sharpenAmount = 150; settings.sharpenRadius = 2.5
            case .reduceNoise: settings.reduceNoiseLuminance = 80; settings.reduceNoiseColor = 20
            default: settings.grain.amount = 70
            }
            session.updateFilter(settings, preview: true)
            let live = try #require(session.activeLayer?.adjustment)
            #expect(live.exposure == settings.exposure && live.gradientMap == settings.gradientMap && live.grain == settings.grain)
            if kind == .gaussianBlur { #expect(live.gaussianRadius == 24) }
            if kind == .motionBlur { #expect(live.resolvedMotionAngle == 35 && live.resolvedMotionDistance == 48) }
            if kind == .addNoise {
                #expect(live.resolvedNoiseAmount == 35 && live.resolvedNoiseGaussian && live.resolvedNoiseMonochromatic)
            }
            if kind == .progressiveBlur { #expect(live.filterLayer.progressiveTo == 30 && live.filterLayer.progressiveRadial) }
            if kind == .bloomGlow { #expect(live.filterLayer.bloomAmount == 70 && live.filterLayer.bloomRadius == 10) }
            if kind == .rgbSplit {
                #expect(live.filterLayer.rgbSplitDistance == 20 && live.filterLayer.rgbSplitBlur == 40 && live.filterLayer.rgbSplitRadial)
            }
            if kind == .vignette { #expect(live.filterLayer.vignette?.amount == 70 && live.filterLayer.vignette?.roundness == -40) }
            if kind == .tonalContrast { #expect(live.filterLayer.tonal?.amount == 80 && live.filterLayer.tonal?.radius == 30) }
            if kind == .lensEffects { #expect(live.filterLayer.lens?.effect == .bokeh && live.filterLayer.lens?.bokehShape == .hexagon) }
            if kind == .sharpen { #expect(live.filterLayer.sharpen?.amount == 150 && live.filterLayer.sharpen?.radius == 2.5) }
            if kind == .reduceNoise { #expect(live.filterLayer.reduceNoise?.strength == 80 && live.filterLayer.reduceNoise?.color == 20) }
            await session.commitFilter()
        case .hsv:
            var settings = try #require(session.hueSaturation).settings
            settings.range = .reds
            settings.hue = 80
            settings.band = settings.band.centered(on: 25)
            settings.invertRange = true
            session.updateHueSaturation(settings, preview: true)
            #expect(session.activeLayer?.adjustment?.resolvedHSV == settings)
            await session.commitHueSaturation()
        }
        let saved = try #require(session.activeLayer?.adjustment)
        #expect(session.adjustmentEditingID == nil)
        #expect(session.document?.layers.first { $0.id == baseID }?.asset?.image === asset.image)
        #expect(session.activeLayer?.asset == nil)
        let encoded = try JSONEncoder().encode(saved)
        #expect(try JSONDecoder().decode(LayerAdjustment.self, from: encoded) == saved)
        session.adjustmentEditingID = id
        await session.beginAdjustmentEditing(id)
        switch kind {
        case .invert: return   // filtered out above: nothing to reopen
        case .cameraRaw:
            #expect(session.filterEdit?.settings.cameraRaw == saved.cameraRaw)
            session.updateFilter(FilterSettings(), preview: true)
            session.cancelFilter()
        case .colorFill:
            #expect(session.adjustmentOriginal?.colorFill == saved.colorFill)
            session.setColorFill(.black, layerID: id, documentID: session.document?.id)
            _ = session.finishAdjustmentEditing(commit: true)
        case .levels:
            #expect(session.levels?.settings == saved.levels)
            session.updateLevels(LevelsSettings(), preview: true)
            session.cancelLevels()
        case .curves, .exposure, .gradientMap, .grain, .blackWhite, .colorBalance, .gaussianBlur, .motionBlur, .addNoise,
             .progressiveBlur, .bloomGlow, .rgbSplit:
            let reopened = try #require(session.filterEdit).settings
            #expect(FilterLayerSettings(reopened) == saved.filterLayer)
            #expect(reopened.curves == saved.curves && reopened.exposure == saved.exposure
                    && reopened.gradientMap == saved.gradientMap && reopened.grain == saved.grain
                    && reopened.blackWhite == saved.blackWhite && reopened.colorBalance == saved.colorBalance)
            #expect(reopened.radius == saved.gaussianRadius && reopened.angle == saved.resolvedMotionAngle
                    && reopened.distance == saved.resolvedMotionDistance)
            #expect(reopened.amount == saved.resolvedNoiseAmount && reopened.gaussian == saved.resolvedNoiseGaussian
                    && reopened.monochromatic == saved.resolvedNoiseMonochromatic)
            session.updateFilter(FilterSettings(), preview: true)
            session.cancelFilter()
        case .vignette, .lensEffects, .tonalContrast, .sharpen, .reduceNoise:
            // Their settings reopen in the filter's panel as they were saved.
            let reopened = try #require(session.filterEdit).settings
            switch kind {
            case .vignette: #expect(VignetteLayerSettings(reopened) == saved.filterLayer.vignette)
            case .tonalContrast: #expect(TonalLayerSettings(reopened) == saved.filterLayer.tonal)
            case .sharpen: #expect(SharpenLayerSettings(reopened) == saved.filterLayer.sharpen)
            case .reduceNoise: #expect(ReduceNoiseLayerSettings(reopened) == saved.filterLayer.reduceNoise)
            default: #expect(reopened.lens.normalized == saved.filterLayer.lens)
            }
            session.updateFilter(FilterSettings(), preview: true)
            session.cancelFilter()
        case .hsv:
            #expect(session.hueSaturation?.settings == saved.resolvedHSV)
            session.updateHueSaturation(HueSaturationSettings(), preview: true)
            session.cancelHueSaturation()
        }
        let persistent = kind == .cameraRaw || kind == .colorFill || kind == .levels || kind == .hsv || kind.filterKind?.isStandardAdjustment == true
        if persistent {
            #expect(session.activeLayer?.adjustment != saved)
            session.undo()
        }
        #expect(session.activeLayer?.adjustment == saved)
        #expect(session.adjustmentEditingID == nil)
        session.undo()
        #expect(session.activeLayer?.adjustment == created)
        session.redo()
        #expect(session.activeLayer?.adjustment == saved)
    }

    @Test func legacyHSVStillDecodesAndRenders() throws {
        let data = try JSONEncoder().encode(LayerAdjustment(kind: .hsv, hue: 120))
        let decoded = try JSONDecoder().decode(LayerAdjustment.self, from: data)
        #expect(decoded.hsvSettings == nil)
        #expect(decoded.resolvedHSV.hue == 120)
    }
}

@MainActor struct DockedAdjustmentLifecycleTests {
    @Test func dockedEditorsAllowLayerNavigationButKeepMutationsBlocked() throws {
        let session = EditorSession()
        session.createDocument(width: 2, height: 2)
        session.insert(try AdjustmentLayerTests().image(.white))
        session.beginLevels()
        #expect(session.layersLookEditable)
        #expect(!session.canEditLayers)
    }

    @Test func replacingDocumentInvalidatesAdjustmentSamplingEvenWithSameLayerID() async throws {
        let session = EditorSession()
        session.createDocument(width: 2, height: 2)
        session.insert(try AdjustmentLayerTests().image(.white))
        session.addAdjustment(.curves)
        let id = try #require(session.adjustmentEditingID)
        let sampling = Task { await session.beginAdjustmentEditing(id) }
        await Task.yield()
        let oldLayers = try #require(session.document).layers
        session.document = CanvasDocument(width: 2, height: 2, layers: oldLayers)
        await sampling.value
        #expect(session.adjustmentEditingID == nil)
        #expect(session.adjustmentOriginal == nil)
        #expect(session.filterEdit == nil)
    }
}

extension DockedAdjustmentLifecycleTests {
    @Test(arguments: PendingAdjustmentResolution.allCases)
    func rasterChangesPersistRegardlessOfLegacyResolution(_ resolution: PendingAdjustmentResolution) async throws {
        let session = EditorSession()
        session.createDocument(width: 2, height: 2)
        let original = try AdjustmentLayerTests().image(.white)
        session.insert(original)
        let before = session.history.undoCount
        session.beginLevels()
        var settings = LevelsSettings()
        settings.ranges[0].outputWhite = 0
        session.updateLevels(settings, preview: false)
        #expect(await session.flushDockedAdjustment())
        #expect(try AdjustmentLayerTests().pixels(#require(session.activeLayer?.asset?.image)).first == 0)
        #expect(session.history.undoCount == before + 1)
        let resolved = await session.resolveDockedAdjustment(resolution)
        #expect(resolved == (resolution != .cancel))
        if resolution == .cancel { await session.commitLevels() }
        #expect(session.levels == nil)
        session.undo()
        #expect(session.activeLayer?.asset?.image === original.image)
        session.redo()
        #expect(try AdjustmentLayerTests().pixels(#require(session.activeLayer?.asset?.image)).first == 0)
    }

    @Test(arguments: PendingAdjustmentResolution.allCases)
    func sameKindLayerTargetsResolveIndependentlyInsideGroups(_ resolution: PendingAdjustmentResolution) async throws {
        let session = EditorSession()
        session.createDocument(width: 2, height: 2)
        session.insert(try AdjustmentLayerTests().image(.white))
        session.addAdjustment(.exposure)
        let firstID = try #require(session.adjustmentEditingID)
        session.finishAdjustmentEditing(commit: false)
        session.addAdjustment(.exposure)
        let secondID = try #require(session.adjustmentEditingID)
        session.finishAdjustmentEditing(commit: false)
        let folder = ImageLayer(id: UUID(), asset: nil, name: "Nested", isVisible: true,
                                transform: LayerTransform(origin: .zero, size: CGSize(width: 2, height: 2)), isGroup: true)
        session.document?.layers.insert(folder, at: 0)
        session.document?.layers[1].parentID = folder.id
        session.document?.layers[2].parentID = folder.id
        session.document?.layers[3].parentID = folder.id
        var second = LayerAdjustment(kind: .exposure)
        second.exposure.exposure = -1
        session.updateAdjustment(secondID, value: second)
        session.requestAdjustmentEditing(firstID)
        await session.beginAdjustmentEditing(firstID)
        var settings = try #require(session.filterEdit).settings
        settings.exposure.exposure = 2
        session.updateFilter(settings, preview: true)
        let before = session.history.undoCount
        let resolved = await session.resolveDockedAdjustment(resolution)
        if resolution == .cancel {
            #expect(!resolved)
            #expect(session.adjustmentEditingID == firstID)
            #expect(session.document?.layers.first(where: { $0.id == firstID })?.adjustment?.exposure.exposure == 2)
            session.finishAdjustmentEditing(commit: false)
            return
        }
        #expect(resolved)
        session.requestAdjustmentEditing(secondID)
        await session.beginAdjustmentEditing(secondID)
        #expect(session.activeLayerID == secondID)
        #expect(session.filterEdit?.settings.exposure.exposure == -1)
        #expect(session.adjustmentOriginal?.exposure.exposure == -1)
        #expect(session.document?.layers.first(where: { $0.id == firstID })?.adjustment?.exposure.exposure == 2)
        session.finishAdjustmentEditing(commit: false)
        #expect(session.history.undoCount == before)
        if resolution != .cancel {
            session.undo()
            #expect(session.document?.layers.first(where: { $0.id == firstID })?.adjustment?.exposure.exposure == 0)
            session.redo()
            #expect(session.document?.layers.first(where: { $0.id == firstID })?.adjustment?.exposure.exposure == 2)
        }
        #expect(session.document?.layers.first(where: { $0.id == secondID })?.parentID == folder.id)
    }

    @Test(arguments: PendingAdjustmentResolution.allCases)
    func loadingTargetCanBeResolvedBeforeProjectSwitchWithoutPublishingStaleSample(_ resolution: PendingAdjustmentResolution) async throws {
        let workspace = ProjectWorkspace()
        let first = workspace.current
        first.session.createDocument(width: 2, height: 2)
        first.session.insert(try AdjustmentLayerTests().image(.white))
        let second = workspace.addTab(reuseEmpty: false)
        second.session.createDocument(width: 3, height: 3)
        workspace.select(first.id)
        first.session.addAdjustment(.curves)
        let id = try #require(first.session.adjustmentEditingID)
        #expect(workspace.canSwitch)
        let sampling = Task { await first.session.beginAdjustmentEditing(id) }
        let resolved = await first.session.resolveDockedAdjustment(resolution)
        if resolved { workspace.select(second.id) }
        await sampling.value
        if resolution == .cancel {
            #expect(workspace.current === first)
            #expect(first.session.adjustmentEditingID == id)
            first.session.finishAdjustmentEditing(commit: false)
        } else {
            #expect(workspace.current === second)
            #expect(first.session.filterEdit == nil)
            #expect(first.session.adjustmentEditingID == nil)
            #expect(first.session.adjustmentOriginal == nil)
        }
        #expect(second.session.document?.layers.isEmpty == true)
        #expect(second.session.history.undoCount == 0)
    }
}

extension DockedAdjustmentLifecycleTests {
    @Test func reloadingSameProjectInvalidatesAnOutstandingSampler() async throws {
        let session = EditorSession()
        session.createDocument(width: 2, height: 2)
        session.insert(try AdjustmentLayerTests().image(.white))
        session.addAdjustment(.levels)
        let id = try #require(session.adjustmentEditingID)
        let snapshot = try #require(session.projectSnapshot())
        let sampling = Task { await session.beginAdjustmentEditing(id) }
        await Task.yield()
        session.installProject(snapshot, from: URL(fileURLWithPath: "/tmp/reloaded.comp"))
        await sampling.value
        #expect(session.document?.id == snapshot.manifest.documentID)
        #expect(session.adjustmentEditingID == nil)
        #expect(session.levels == nil)
        #expect(session.adjustmentOriginal == nil)
        #expect(session.history.undoCount == 0)
    }

    @Test func matchingImageCommandRevealsSameAdjustmentWithoutLosingPendingSettings() async throws {
        let session = EditorSession()
        session.createDocument(width: 2, height: 2)
        session.insert(try AdjustmentLayerTests().image(.white))
        session.addAdjustment(.exposure)
        let id = try #require(session.adjustmentEditingID)
        await session.beginAdjustmentEditing(id)
        var settings = try #require(session.filterEdit).settings
        settings.exposure.exposure = 1.5
        session.updateFilter(settings, preview: true)
        let revision = session.dockedAdjustmentRevision
        #expect(session.canBeginDockedAdjustment(.exposure))
        #expect(!session.canBeginDockedAdjustment(.curves))
        #expect(!session.canBeginLevels)
        #expect(!session.canBeginHueSaturation)
        session.beginFilter(.exposure)
        #expect(session.dockedAdjustmentRevision > revision)
        #expect(session.filterEdit?.settings.exposure.exposure == 1.5)
        #expect(session.adjustmentEditingID == id)
        #expect(session.document?.layers.count == 2)
        session.finishAdjustmentEditing(commit: false)
    }

    @Test func reopeningHueAfterFinalizingDoesNotKeepThePreviousRenderTask() async throws {
        let session = EditorSession()
        session.createDocument(width: 2, height: 2)
        session.insert(try AdjustmentLayerTests().image(.white))
        session.beginHueSaturation()
        var first = HueSaturationSettings()
        first.lightness = -100
        session.updateHueSaturation(first, preview: true)
        let cancelledTask = session.hueSaturationTask
        #expect(await session.resolveDockedAdjustment(.discard))
        session.beginHueSaturation()
        var second = HueSaturationSettings()
        second.lightness = 50
        session.updateHueSaturation(second, preview: true)
        let secondEdit = try #require(session.hueSaturation)
        await cancelledTask?.value
        await session.hueSaturationTask?.value
        #expect(session.hueSaturation === secondEdit)
        #expect(try AdjustmentLayerTests().pixels(#require(session.activeLayer?.asset?.image)).first == 128)
        session.cancelHueSaturation()
    }
}

extension DockedAdjustmentLifecycleTests {
    @Test func liveLayerSettingsAreSavedAndUndoableBeforeNavigation() async throws {
        let session = EditorSession()
        session.createDocument(width: 2, height: 2)
        session.insert(try AdjustmentLayerTests().image(.white))
        session.addAdjustment(.exposure)
        let id = try #require(session.adjustmentEditingID)
        await session.beginAdjustmentEditing(id)
        let before = session.history.undoCount
        var settings = try #require(session.filterEdit).settings
        settings.exposure.exposure = -2
        session.updateFilter(settings, preview: true)
        #expect(session.projectSnapshot()?.manifest.layers.first(where: { $0.id == id })?.adjustment?.exposure.exposure == -2)
        #expect(session.history.undoCount == before + 1)
        #expect(session.isModified)
        #expect(session.canUndo)
        session.undo()
        #expect(session.activeLayer?.adjustment?.exposure.exposure == 0)
        session.redo()
        #expect(session.activeLayer?.adjustment?.exposure.exposure == -2)
    }

    @Test func liveRasterLevelsAreSavedBeforeNavigationAndUseAbsoluteSettings() async throws {
        let session = EditorSession()
        session.createDocument(width: 2, height: 2)
        let original = try AdjustmentLayerTests().image(.white)
        session.insert(original)
        session.beginLevels()
        var settings = LevelsSettings()
        settings.ranges[0].outputWhite = 64
        session.updateLevels(settings, preview: true)
        await session.levels?.previewTask?.value
        settings.ranges[0].outputWhite = 128
        session.updateLevels(settings, preview: true)
        await session.levels?.previewTask?.value
        let id = try #require(session.activeLayerID)
        let image = try #require(session.projectSnapshot()?.images[id]?.image)
        #expect(try AdjustmentLayerTests().pixels(image).first == 128)
        #expect(session.levels != nil)
        #expect(session.canUndo)
        session.undo()
        #expect(session.activeLayer?.asset?.image === original.image)
    }
}

extension DockedAdjustmentLifecycleTests {
    @Test func resetIsImmediateAndUndoRestoresTheLastAppliedSettings() async throws {
        let session = EditorSession()
        session.createDocument(width: 2, height: 2)
        let original = try AdjustmentLayerTests().image(.white)
        session.insert(original)
        session.beginLevels()
        var settings = LevelsSettings()
        settings.ranges[0].outputWhite = 64
        session.updateLevels(settings, preview: true)
        #expect(await session.flushDockedAdjustment())
        session.separateDockedAdjustmentUndoStep()
        session.updateLevels(LevelsSettings(), preview: true)
        #expect(await session.flushDockedAdjustment())
        #expect(session.activeLayer?.asset?.image === original.image)
        session.undo()
        #expect(try AdjustmentLayerTests().pixels(#require(session.activeLayer?.asset?.image)).first == 64)
    }

    @Test func pendingRasterChangesFlushWithoutPromptAndCannotOverwriteUndo() async throws {
        let session = EditorSession()
        session.createDocument(width: 2, height: 2)
        let original = try AdjustmentLayerTests().image(.white)
        session.insert(original)
        session.beginHueSaturation()
        session.updateHueSaturation(HueSaturationSettings(lightness: -100), preview: true)
        let first = session.dockedAdjustmentRenderTask
        session.updateHueSaturation(HueSaturationSettings(lightness: -50), preview: true)
        #expect(!session.canUndo)
        #expect(session.isModified)
        #expect(await session.prepareForAdjustmentNavigation())
        #expect(!session.adjustmentResolutionPresented)
        #expect(try AdjustmentLayerTests().pixels(#require(session.activeLayer?.asset?.image)).first == 128)
        session.undo()
        await first?.value
        #expect(session.activeLayer?.asset?.image === original.image)
    }

    @Test func replacedDocumentNeverReceivesAnOldRasterRender() async throws {
        let session = EditorSession()
        session.createDocument(width: 2, height: 2)
        session.insert(try AdjustmentLayerTests().image(.white))
        session.beginLevels()
        var settings = LevelsSettings()
        settings.ranges[0].outputWhite = 0
        session.updateLevels(settings, preview: true)
        let task = session.dockedAdjustmentRenderTask
        let oldLayers = try #require(session.document).layers
        session.document = CanvasDocument(width: 2, height: 2, layers: oldLayers)
        await task?.value
        #expect(session.levels == nil)
        #expect(try AdjustmentLayerTests().pixels(#require(session.activeLayer?.asset?.image)).first == 255)
    }

    @Test func failedRasterRenderBlocksFlushAndCanBeRetried() async throws {
        let session = EditorSession()
        session.createDocument(width: 2, height: 2)
        let original = try AdjustmentLayerTests().image(.white)
        session.insert(original)
        session.beginLevels()
        let documentID = try #require(session.document?.id)
        let layerID = try #require(session.activeLayerID)
        session.queueDockedPixels(DockedPixelRender(documentID: documentID, layerID: layerID, name: "Levels", originalImage: original.image) {
            throw ExportError.render
        })
        #expect(await !session.flushDockedAdjustment())
        #expect(session.brushError != nil)
        #expect(session.activeLayer?.asset?.image === original.image)
        #expect(await !session.prepareForAdjustmentNavigation())
        #expect(session.levels != nil)
        var settings = LevelsSettings()
        settings.ranges[0].outputWhite = 0
        session.updateLevels(settings, preview: true)
        #expect(await session.flushDockedAdjustment())
        #expect(try AdjustmentLayerTests().pixels(#require(session.activeLayer?.asset?.image)).first == 0)
    }

    @Test func savedRevisionRemainsReachableWhenLaterSlidersMoveDuringWriting() async throws {
        let session = EditorSession()
        session.createDocument(width: 2, height: 2)
        session.insert(try AdjustmentLayerTests().image(.white))
        session.addAdjustment(.exposure)
        let id = try #require(session.adjustmentEditingID)
        await session.beginAdjustmentEditing(id)
        var settings = try #require(session.filterEdit).settings
        settings.exposure.exposure = -1
        session.updateFilter(settings, preview: true)
        session.separateDockedAdjustmentUndoStep()
        let savedRevision = session.history.currentRevision
        settings.exposure.exposure = -2
        session.updateFilter(settings, preview: true)
        session.history.markSaved(savedRevision)
        #expect(session.isModified)
        session.undo()
        #expect(session.activeLayer?.adjustment?.exposure.exposure == -1)
        #expect(!session.isModified)
    }
}
