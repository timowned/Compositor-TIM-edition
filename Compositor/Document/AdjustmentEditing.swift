import AppKit

/// How to finish the current adjustment before navigating to another target.
enum PendingAdjustmentResolution: CaseIterable {
    case apply, discard, cancel
}

extension EditorSession {
    var isPersistentAdjustmentEditing: Bool {
        guard let id = adjustmentEditingID,
              let kind = adjustmentOriginal?.kind ?? document?.layers.first(where: { $0.id == id })?.adjustment?.kind else { return false }
        return kind == .cameraRaw || kind == .colorFill || kind == .levels || kind == .hsv || kind.filterKind?.isStandardAdjustment == true
    }

    var dockedAdjustmentTitle: String? {
        if let id = adjustmentEditingID,
           let kind = document?.layers.first(where: { $0.id == id })?.adjustment?.kind {
            if kind == .cameraRaw || kind == .colorFill || kind == .levels || kind == .hsv || kind.filterKind?.isStandardAdjustment == true { return kind.rawValue }
            return nil
        }
        if levels != nil { return "Levels" }
        if hueSaturation != nil { return "Hue/Saturation" }
        if let edit = filterEdit, (edit.kind.isStandardAdjustment || (edit.kind == .cameraRaw && smartFilterEditing != nil)), !edit.repeating { return edit.kind.rawValue }
        return nil
    }

    /// Navigation alone may resolve a docked edit. Painting, layer mutations and floating editors remain blocked.
    var canNavigateLayers: Bool {
        if dockedAdjustmentTitle == nil { return canEditLayers }
        return document != nil && !isProjectBusy && !isImporting && brushStroke == nil && warpStroke == nil
            && selectionAmountOperation == nil && colorRange == nil && textDraft == nil && colorPicker == nil
            && !showsNewDocument && !showsImporter && renamingLayerID == nil && cropRect == nil
            && gradientEdit == nil && pixelMove == nil && transformEdit == nil && importError == nil
            && !showsConversionSheet && !adjustmentNavigationPending && !adjustmentResolutionPresented
    }

    /// The Image menu can change adjustment kind while an image's docked preview is pending.
    var canBeginDockedAdjustment: Bool {
        canAdjustColors || (dockedAdjustmentTitle != nil && canNavigateLayers && selectedLayerIDs.count == 1
            && activeLayer?.asset != nil && !isMaskSelected && activeLayer?.isGroup == false)
    }

    func canBeginDockedAdjustment(_ kind: FilterKind) -> Bool {
        canBeginDockedAdjustment || (activeLayer?.adjustment?.kind.filterKind == kind && canNavigateLayers)
    }
    var canBeginLevels: Bool { canBeginDockedAdjustment || (activeLayer?.adjustment?.kind == .levels && canNavigateLayers) }
    var canBeginHueSaturation: Bool { canBeginDockedAdjustment || (activeLayer?.adjustment?.kind == .hsv && canNavigateLayers) }

    @discardableResult
    func resolveDockedAdjustment(_ resolution: PendingAdjustmentResolution) async -> Bool {
        guard dockedAdjustmentTitle != nil else { return await flushDockedAdjustment() }
        guard resolution != .cancel, !isProjectBusy else { return false }
        let documentID = document?.id
        let previousError = brushError
        guard await flushDockedAdjustment() else { return false }
        if adjustmentEditingID != nil, adjustmentOriginal == nil || adjustmentOriginal?.kind == .colorFill {
            _ = finishAdjustmentEditing(commit: true)
        } else if levels != nil { await commitLevels() }
        else if hueSaturation != nil { await commitHueSaturation() }
        else { await commitFilter() }

        return document?.id == documentID && dockedAdjustmentTitle == nil && brushError == previousError
    }

    func prepareForAdjustmentNavigation() async -> Bool {
        guard dockedAdjustmentTitle != nil else { return await flushDockedAdjustment() }
        return await resolveDockedAdjustment(.apply)
    }

    /// Leaving the editor settles its live edit before exposing layer controls.
    func showLayersTab() {
        guard dockedAdjustmentTitle != nil else { showsAdjustmentTab = false; showsCameraRawTab = false; return }
        if case .gradientMap = colorPicker?.target { closeColorPicker(commit: true) }
        requestAdjustmentNavigation { [weak self] in
            self?.showsAdjustmentTab = false
            self?.showsCameraRawTab = false
        }
    }

    /// Each raster layer keeps its own Camera Raw settings in its editable filter stack.
    func showCameraRawTab() {
        if filterEdit?.kind == .cameraRaw, smartFilterEditing?.layerID == activeLayerID {
            showsCameraRawTab = true
            showsAdjustmentTab = false
            return
        }
        if dockedAdjustmentTitle != nil {
            requestAdjustmentNavigation { [weak self] in self?.showCameraRawTab() }
            return
        }
        showsAdjustmentTab = false
        showsCameraRawTab = true
        guard canEditLayers, !isMaskSelected, selectedLayerIDs.count == 1, let layer = activeLayer,
              layer.asset != nil, !layer.isGroup, layer.adjustment == nil,
              layer.text == nil, layer.shape == nil, layer.gifAnimation == nil, layer.movie == nil else { return }
        openCameraRaw(for: layer)
    }

    func showAdjustmentsTab() {
        if showsCameraRawTab, dockedAdjustmentTitle != nil {
            requestAdjustmentNavigation { [weak self] in
                self?.showsCameraRawTab = false
                self?.showAdjustmentsTab()
            }
            return
        }
        showsCameraRawTab = false
        showsAdjustmentTab = true
        guard dockedAdjustmentTitle == nil, let layer = activeLayer, let kind = layer.adjustment?.kind,
              kind == .colorFill || kind == .levels || kind == .hsv || kind.filterKind?.isStandardAdjustment == true else { return }
        requestAdjustmentEditing(layer.id)
    }

    /// Capture the document before any modal or render can suspend this request.
    func requestAdjustmentNavigation(_ action: @escaping @MainActor () -> Void) {
        guard !adjustmentNavigationPending, canNavigateLayers else { return }
        let documentID = document?.id
        adjustmentNavigationPending = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.adjustmentNavigationPending = false }
            guard await self.prepareForAdjustmentNavigation(), self.document?.id == documentID else { return }
            self.adjustmentNavigationPending = false
            action()
        }
    }

    func requestAdjustmentEditing(_ id: UUID) {
        guard document?.layers.first(where: { $0.id == id })?.adjustment?.kind.isEditable == true else { return }
        if adjustmentEditingID == id { dockedAdjustmentRevision += 1; return }
        if dockedAdjustmentTitle != nil {
            requestAdjustmentNavigation { [weak self] in self?.requestAdjustmentEditing(id) }
            return
        }
        guard canEditLayers else { return }
        selectLayerTarget(id, mask: false)
        adjustmentEditingID = id
    }

    func setColorFill(_ color: PaletteColor, layerID: UUID, documentID: UUID?) {
        guard document?.id == documentID, adjustmentEditingID == layerID,
              var value = document?.layers.first(where: { $0.id == layerID })?.adjustment,
              value.kind == .colorFill else { return }
        value.colorFill = AdjustmentColor(color)
        guard value.isValid else { return }
        beginEdit("Change Color Fill")
        updateAdjustment(layerID, value: value)
        endEdit(coalescingID: dockedAdjustmentHistoryID)
    }

    /// A replacement project must never inherit a preview or a still-running sampler from its predecessor.
    func invalidateAdjustmentEditors() {
        _ = finishSmartFilter(commit: false)
        smartFilterAssetCache.removeAll()
        selectedSmartFilter = nil
        adjustmentEditGeneration += 1
        dockedAdjustmentRenderGeneration += 1
        dockedAdjustmentRenderTask?.cancel()
        dockedAdjustmentRenderTask = nil
        dockedAdjustmentPending = nil
        dockedAdjustmentRenderFailed = false
        dockedAdjustmentPixelSource = nil
        dockedAdjustmentAppliedImage = nil
        dockedAdjustmentHistoryID = UUID()
        _ = finishAdjustmentEditing(commit: false)
        levels?.previewTask?.cancel()
        levels?.histogramTask?.cancel()
        filterEdit?.previewTask?.cancel()
        filterEdit?.cameraRawScopeTask?.cancel()
        hueSaturationTask?.cancel()
        hueSaturationTask = nil
        hueSaturationPending = nil
        levels = nil
        hueSaturation = nil
        filterEdit = nil
        hueSampleMode = nil
        hueTargeting = false
        hueTargetDrag = nil
    }

    /// Uses the ordinary color editors, but sends their changes to layer metadata.
    /// The source is only for the histogram and sampling; it never replaces layer pixels.
    func beginAdjustmentEditing(_ id: UUID) async {
        guard adjustmentEditingID == id, adjustmentOriginal == nil,
              levels == nil, hueSaturation == nil, filterEdit == nil,
              let snapshot = projectSnapshot(),
              let index = snapshot.manifest.layers.firstIndex(where: { $0.id == id }),
              let original = snapshot.manifest.layers[index].adjustment else { return }
        if original.kind == .colorFill {
            adjustmentOriginal = original
            dockedAdjustmentHistoryID = UUID()
            return
        }
        let documentID = document?.id
        let generation = adjustmentEditGeneration
        var manifest = snapshot.manifest
        // Keep records for live-mask references and group ancestry, but exclude the
        // adjustment itself and everything above it from the sampling image.
        let underneath = Set(LayerHierarchy.entries(manifest.layers).prefix { $0.layer.id != id }.map { $0.layer.id })
        for i in manifest.layers.indices where manifest.layers[i].isGroup != true && !underneath.contains(manifest.layers[i].id) {
            manifest.layers[i].isVisible = false
        }
        let source = ProjectSnapshot(manifest: manifest, images: snapshot.images, masks: snapshot.masks,
                                     animations: snapshot.animations)
        do {
            let raster = try await ImageExporter.shared.render(source)
            guard !Task.isCancelled, document?.id == documentID, adjustmentEditGeneration == generation,
                  adjustmentEditingID == id, adjustmentOriginal == nil else { return }
            let asset = ImportedImage(image: raster.image, thumbnail: try PixelAdjust.thumbnail(of: raster.image), name: "Adjustment input")
            let layer = ImageLayer(asset: asset, origin: .zero)
            switch original.kind {
            case .invert, .colorFill: break
            case .levels:
                let edit = try LevelsEdit(layer: layer, selection: nil)
                edit.settings = original.levels
                levels = edit
                let job = edit.previewJob
                edit.histogramTask = Task { @MainActor [weak self, weak edit] in
                    let bins = await Task.detached(priority: .userInitiated) { try? LevelsFilter.histogram(job) }.value
                    guard let self, let edit, self.levels === edit, !Task.isCancelled else { return }
                    if let bins { edit.histogram = bins }
                    edit.histogramReady = true
                }
            case .hsv:
                let edit = try HueSaturationEdit(layerID: layer.id, original: asset, selection: nil, transform: layer.transform)
                edit.settings = original.resolvedHSV
                hueSaturation = edit
            case .cameraRaw, .curves, .exposure, .gradientMap, .grain, .blackWhite, .colorBalance, .gaussianBlur, .motionBlur, .addNoise,
                 .progressiveBlur, .bloomGlow, .rgbSplit, .vignette, .lensEffects, .tonalContrast, .sharpen, .reduceNoise:
                var settings = original.filterLayer.applied(to: FilterSettings())
                settings.curves = original.curves
                settings.exposure = original.exposure
                settings.gradientMap = original.gradientMap
                settings.grain = original.grain
                settings.blackWhite = original.blackWhite
                settings.colorBalance = original.colorBalance
                settings.cameraRaw = original.cameraRaw
                settings.radius = original.gaussianRadius
                settings.preserveTransparency = original.blurPreserveTransparency ?? false
                settings.angle = original.resolvedMotionAngle
                settings.distance = original.resolvedMotionDistance
                settings.amount = original.resolvedNoiseAmount
                settings.gaussian = original.resolvedNoiseGaussian
                settings.monochromatic = original.resolvedNoiseMonochromatic
                filterEdit = try FilterEdit(kind: original.kind.filterKind ?? .curves, layer: layer, selection: nil, settings: settings, seed: original.resolvedNoiseSeed)
            }
            adjustmentOriginal = original
            dockedAdjustmentHistoryID = UUID()
            if original.kind == .cameraRaw, let edit = filterEdit { queueCameraRawScope(edit) }
            if !isPersistentAdjustmentEditing { beginEdit("Edit \(original.kind.rawValue) Adjustment") }
        } catch {
            guard document?.id == documentID, adjustmentEditGeneration == generation, adjustmentEditingID == id else { return }
            adjustmentEditingID = nil
            brushError = error.localizedDescription
        }
    }

    private var editedAdjustment: LayerAdjustment? {
        guard var value = adjustmentOriginal else { return nil }
        switch value.kind {
        // Nothing to carry back: Invert has no settings.
        case .invert: break
        case .colorFill:
            return document?.layers.first(where: { $0.id == adjustmentEditingID })?.adjustment
        case .levels:
            guard let levels else { return nil }
            value.levels = levels.settings
        case .hsv:
            guard let hueSaturation else { return nil }
            value.hsvSettings = hueSaturation.settings
        case .cameraRaw, .curves, .exposure, .gradientMap, .grain, .blackWhite, .colorBalance, .gaussianBlur, .motionBlur, .addNoise,
             .progressiveBlur, .bloomGlow, .rgbSplit, .vignette, .lensEffects, .tonalContrast, .sharpen, .reduceNoise:
            guard let filterEdit else { return nil }
            switch value.kind {
            case .cameraRaw: value.cameraRaw = filterEdit.renderSettings().cameraRaw
            case .exposure: value.exposure = filterEdit.settings.exposure
            case .gradientMap: value.gradientMap = filterEdit.settings.gradientMap
            case .grain: value.grain = filterEdit.settings.grain
            case .blackWhite: value.blackWhite = filterEdit.settings.blackWhite
            case .colorBalance: value.colorBalance = filterEdit.settings.colorBalance
            case .gaussianBlur:
                value.gaussianRadius = filterEdit.settings.radius
                value.blurPreserveTransparency = filterEdit.settings.preserveTransparency
            case .motionBlur:
                value.resolvedMotionAngle = filterEdit.settings.angle
                value.resolvedMotionDistance = filterEdit.settings.distance
            case .addNoise:
                value.resolvedNoiseAmount = filterEdit.settings.amount
                value.resolvedNoiseGaussian = filterEdit.settings.gaussian
                value.resolvedNoiseMonochromatic = filterEdit.settings.monochromatic
            case .progressiveBlur, .bloomGlow, .rgbSplit: value.filterLayer = FilterLayerSettings(filterEdit.settings)
            case .vignette: value.filterLayer.vignette = VignetteLayerSettings(filterEdit.settings)
            case .tonalContrast: value.filterLayer.tonal = TonalLayerSettings(filterEdit.settings)
            case .lensEffects: value.filterLayer.lens = filterEdit.settings.lens.normalized
            case .sharpen: value.filterLayer.sharpen = SharpenLayerSettings(filterEdit.settings)
            case .reduceNoise: value.filterLayer.reduceNoise = ReduceNoiseLayerSettings(filterEdit.settings)
            default: value.curves = filterEdit.settings.curves
            }
        }
        return value
    }

    @discardableResult
    func previewAdjustmentEditing(preview: Bool) -> Bool {
        guard let id = adjustmentEditingID, let original = adjustmentOriginal,
              let value = editedAdjustment else { return false }
        if isPersistentAdjustmentEditing {
            beginEdit("Edit \(original.kind.rawValue) Adjustment")
            updateAdjustment(id, value: value)
            endEdit(coalescingID: dockedAdjustmentHistoryID)
        } else {
            updateAdjustment(id, value: preview ? value : original)
        }
        return true
    }

    /// Docked settings already belong to the project; floating filter editors retain their explicit lifecycle.
    @discardableResult
    func finishAdjustmentEditing(commit: Bool) -> Bool {
        guard let id = adjustmentEditingID else { return false }
        guard let original = adjustmentOriginal else {
            adjustmentEditingID = nil
            return true
        }
        let persistent = isPersistentAdjustmentEditing
        if !persistent { updateAdjustment(id, value: commit ? (editedAdjustment ?? original) : original) }
        levels?.previewTask?.cancel()
        levels?.histogramTask?.cancel()
        filterEdit?.previewTask?.cancel()
        filterEdit?.cameraRawScopeTask?.cancel()
        hueSaturationTask?.cancel()
        hueSaturationTask = nil
        hueSaturationPending = nil
        hueSampleMode = nil
        hueTargeting = false
        hueTargetDrag = nil
        levels = nil
        hueSaturation = nil
        filterEdit = nil
        if !persistent { endEdit() }
        adjustmentOriginal = nil
        adjustmentEditingID = nil
        canvasFocusRequest += 1
        brushRevision += 1
        return true
    }
}

/// A full-quality raster request captures immutable source pixels, never the result of an earlier slider update.
nonisolated struct DockedPixelRender: @unchecked Sendable {
    let documentID: UUID
    let layerID: UUID
    let name: String
    let originalImage: CGImage
    let render: @Sendable () throws -> ImportedImage
}

extension EditorSession {
    /// Reset and a captured save form distinct undo boundaries from a nearby slider gesture.
    func separateDockedAdjustmentUndoStep() { dockedAdjustmentHistoryID = UUID() }

    /// Save, export and navigation wait for the newest slider values without closing the controls.
    @discardableResult
    func flushDockedAdjustment() async -> Bool {
        while let task = dockedAdjustmentRenderTask { await task.value }
        return !dockedAdjustmentRenderFailed
    }

    func queueDockedPixels(_ request: DockedPixelRender) {
        guard let layer = document?.layers.first(where: { $0.id == request.layerID }),
              document?.id == request.documentID else { return }
        if dockedAdjustmentPixelSource == nil {
            dockedAdjustmentPixelSource = layer
            dockedAdjustmentAppliedImage = request.originalImage
            dockedAdjustmentHistoryID = UUID()
        }
        dockedAdjustmentPending = request
        dockedAdjustmentRenderFailed = false
        brushRevision += 1
        guard dockedAdjustmentRenderTask == nil else { return }
        let generation = dockedAdjustmentRenderGeneration
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.dockedAdjustmentRenderGeneration == generation {
                    self.dockedAdjustmentRenderTask = nil
                    self.levels?.previewTask = nil
                    self.filterEdit?.previewTask = nil
                    self.hueSaturationTask = nil
                    if Task.isCancelled {
                        self.dockedAdjustmentRenderFailed = true
                        self.brushError = "The adjustment could not finish rendering."
                    }
                    self.brushRevision += 1
                }
            }
            while let request = self.dockedAdjustmentPending {
                self.dockedAdjustmentPending = nil
                let result = await Task.detached(priority: .userInitiated) { Result { try request.render() } }.value
                guard !Task.isCancelled, self.dockedAdjustmentRenderGeneration == generation,
                      self.document?.id == request.documentID else { return }
                // A newer request already supersedes this render. Publishing it would briefly save stale settings.
                if self.dockedAdjustmentPending != nil { continue }
                do {
                    let asset = try result.get()
                    guard let index = self.document?.layers.firstIndex(where: { $0.id == request.layerID }),
                          let current = self.document?.layers[index],
                          self.displayedAsset(for: current)?.image === self.dockedAdjustmentAppliedImage,
                          let source = self.dockedAdjustmentPixelSource,
                          self.pixelEditTransformMatches(current, transform: source.transform) else {
                        self.dockedAdjustmentRenderFailed = true
                        self.brushError = "The adjustment target changed before it could be updated."
                        continue
                    }
                    let edited = try self.layerByEditingPixels(current, asset: asset, transform: current.transform, mask: current.mask)
                    self.beginEdit(request.name)
                    self.document?.layers[index] = edited
                    self.endEdit(coalescingID: self.dockedAdjustmentHistoryID)
                    if let updated = self.document?.layers[index] {
                        self.dockedAdjustmentAppliedImage = self.displayedAsset(for: updated)?.image
                    }
                    self.brushRevision += 1
                } catch {
                    self.dockedAdjustmentRenderFailed = true
                    self.brushError = error.localizedDescription
                }
            }
        }
        dockedAdjustmentRenderTask = task
        levels?.previewTask = task
        filterEdit?.previewTask = task
        if hueSaturation != nil { hueSaturationTask = task }
    }

    func persistDockedLevels(_ edit: LevelsEdit) {
        guard let documentID = document?.id else { return }
        let original = edit.original
        let job = LevelsJob(image: original.image, settings: edit.settings, selection: edit.selection, mapping: edit.mapping)
        queueDockedPixels(DockedPixelRender(documentID: documentID, layerID: edit.layerID, name: "Levels", originalImage: original.image) {
            if job.settings.isIdentity { return original }
            if let deep = try DeepLayer.flattened(original) {
                let result = try DeepLayer.run(deep) { half in
                    try LevelsFilter.run(LevelsJob(image: half, settings: job.settings, selection: job.selection, mapping: job.mapping))
                }
                return try DeepLayer.asset(result, name: "Levels")
            }
            let image = try LevelsFilter.run(job)
            return ImportedImage(image: image, thumbnail: try PixelAdjust.thumbnail(of: image), name: "Levels")
        })
    }

    func persistDockedHueSaturation(_ edit: HueSaturationEdit) {
        guard let documentID = document?.id else { return }
        let original = edit.original
        let job = HueSaturationJob(image: original.image, settings: edit.settings, selection: edit.selection,
                                   pixelToDocument: edit.pixelToDocument, thumbnail: true)
        queueDockedPixels(DockedPixelRender(documentID: documentID, layerID: edit.layerID, name: "Hue/Saturation", originalImage: original.image) {
            if job.settings.isIdentity { return original }
            if let deep = try DeepLayer.flattened(original) {
                var result = try DeepLayer.lookup(deep, cube: HueSaturationFilter.cube(job.settings), dimension: HueSaturationFilter.dimension)
                if let selection = job.selection {
                    result = try PixelAdjust.blend(result, over: deep, through: selection, pixelToDocument: job.pixelToDocument,
                                                   isMask: false, sixteenBit: true)
                }
                return try DeepLayer.asset(result, name: original.name)
            }
            let result = try HueSaturationFilter.run(job)
            return ImportedImage(image: result.image, thumbnail: result.thumbnail ?? result.image, name: original.name)
        })
    }

    func persistDockedFilter(_ edit: FilterEdit) {
        guard let documentID = document?.id else { return }
        let original = edit.original
        let job = FilterJob(kind: edit.kind, image: original.image, settings: edit.renderSettings(), scale: 1,
                            selection: edit.selection, mapping: edit.mapping, seed: edit.seed)
        filterSettings = edit.settings
        queueDockedPixels(DockedPixelRender(documentID: documentID, layerID: edit.layerID, name: edit.kind.rawValue, originalImage: original.image) {
            if let deep = try DeepLayer.flattened(original) {
                var result: CGImage
                if DeepLayer.isHDR(deep), job.kind == .exposure {
                    result = try DeepLayer.exposure(deep, job.settings.exposure)
                } else if let lookup = job.kind.sixteenBitLookup(job.settings) {
                    result = try DeepLayer.lookup(deep, cube: lookup.cube, dimension: lookup.dimension)
                } else {
                    result = try DeepLayer.run(deep, mixesChannels: job.kind.mixesChannels) { half in
                        var run = job
                        run.image = half
                        return try PixelFilter.run(run)
                    }
                    return try DeepLayer.asset(result, name: job.kind.rawValue)
                }
                if let selection = job.selection {
                    result = try PixelAdjust.blend(result, over: deep, through: selection, pixelToDocument: job.mapping,
                                                   isMask: false, sixteenBit: true)
                }
                return try DeepLayer.asset(result, name: job.kind.rawValue)
            }
            let image = try PixelFilter.run(job)
            return ImportedImage(image: image, thumbnail: try PixelAdjust.thumbnail(of: image), name: job.kind.rawValue)
        })
    }

    /// Only editor state is cleared: every rendered change already belongs to the project.
    func closeDockedRasterEditor() {
        levels?.histogramTask?.cancel()
        levels = nil
        hueSaturation = nil
        filterEdit = nil
        hueSampleMode = nil
        hueTargeting = false
        hueTargetDrag = nil
        hueSaturationTask = nil
        hueSaturationPending = nil
        dockedAdjustmentPixelSource = nil
        dockedAdjustmentAppliedImage = nil
        dockedAdjustmentHistoryID = UUID()
        brushRevision += 1
    }
}
