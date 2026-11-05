import AppKit

/// How to finish the current adjustment before navigating to another target.
enum PendingAdjustmentResolution: CaseIterable {
    case apply, discard, cancel
}

extension EditorSession {
    var dockedAdjustmentTitle: String? {
        if let id = adjustmentEditingID,
           let kind = document?.layers.first(where: { $0.id == id })?.adjustment?.kind {
            if kind == .levels || kind == .hsv || kind.filterKind?.isStandardAdjustment == true { return kind.rawValue }
            return nil
        }
        if levels != nil { return "Levels" }
        if hueSaturation != nil { return "Hue/Saturation" }
        if let edit = filterEdit, edit.kind.isStandardAdjustment, !edit.repeating { return edit.kind.rawValue }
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
        guard dockedAdjustmentTitle != nil else { return true }
        guard resolution != .cancel, !isProjectBusy else { return false }
        let documentID = document?.id
        let previousError = brushError
        if resolution == .discard {
            if !finishAdjustmentEditing(commit: false) {
                if levels != nil { cancelLevels() }
                else if hueSaturation != nil { cancelHueSaturation() }
                else { cancelFilter() }
            }
        } else {
            if adjustmentEditingID != nil, adjustmentOriginal == nil {
                // Sampling has not produced any settings to apply yet.
                _ = finishAdjustmentEditing(commit: true)
            } else if levels != nil { await commitLevels() }
            else if hueSaturation != nil { await commitHueSaturation() }
            else { await commitFilter() }
        }
        return document?.id == documentID && dockedAdjustmentTitle == nil && brushError == previousError
    }

    func prepareForAdjustmentNavigation() async -> Bool {
        guard let title = dockedAdjustmentTitle else { return true }
        guard !adjustmentResolutionPresented else { return false }
        adjustmentResolutionPresented = true
        defer { adjustmentResolutionPresented = false }
        let documentID = document?.id
        let generation = adjustmentEditGeneration
        let revision = dockedAdjustmentRevision
        let alert = NSAlert()
        alert.messageText = "Apply changes to \(title)?"
        alert.informativeText = "Apply the current adjustment, discard its changes, or cancel to keep editing."
        alert.addButton(withTitle: "Apply")
        alert.addButton(withTitle: "Discard")
        alert.addButton(withTitle: "Cancel")
        let response = if let window = NSApp.keyWindow { await alert.beginSheetModal(for: window) } else { alert.runModal() }
        guard document?.id == documentID, adjustmentEditGeneration == generation, dockedAdjustmentRevision == revision else { return false }
        let resolution: PendingAdjustmentResolution = response == .alertFirstButtonReturn ? .apply
            : response == .alertSecondButtonReturn ? .discard : .cancel
        return await resolveDockedAdjustment(resolution)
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

    /// A replacement project must never inherit a preview or a still-running sampler from its predecessor.
    func invalidateAdjustmentEditors() {
        adjustmentEditGeneration += 1
        _ = finishAdjustmentEditing(commit: false)
        levels?.previewTask?.cancel()
        levels?.histogramTask?.cancel()
        filterEdit?.previewTask?.cancel()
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
            case .invert: break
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
            case .curves, .exposure, .gradientMap, .grain, .blackWhite, .colorBalance, .gaussianBlur, .motionBlur, .addNoise,
                 .progressiveBlur, .bloomGlow, .rgbSplit, .vignette, .lensEffects, .tonalContrast, .sharpen, .reduceNoise:
                var settings = original.filterLayer.applied(to: FilterSettings())
                settings.curves = original.curves
                settings.exposure = original.exposure
                settings.gradientMap = original.gradientMap
                settings.grain = original.grain
                settings.blackWhite = original.blackWhite
                settings.colorBalance = original.colorBalance
                settings.radius = original.gaussianRadius
                settings.angle = original.resolvedMotionAngle
                settings.distance = original.resolvedMotionDistance
                settings.amount = original.resolvedNoiseAmount
                settings.gaussian = original.resolvedNoiseGaussian
                settings.monochromatic = original.resolvedNoiseMonochromatic
                filterEdit = try FilterEdit(kind: original.kind.filterKind ?? .curves, layer: layer, selection: nil, settings: settings)
            }
            adjustmentOriginal = original
            beginEdit("Edit \(original.kind.rawValue) Adjustment")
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
        case .levels:
            guard let levels else { return nil }
            value.levels = levels.settings
        case .hsv:
            guard let hueSaturation else { return nil }
            value.hsvSettings = hueSaturation.settings
        case .curves, .exposure, .gradientMap, .grain, .blackWhite, .colorBalance, .gaussianBlur, .motionBlur, .addNoise,
             .progressiveBlur, .bloomGlow, .rgbSplit, .vignette, .lensEffects, .tonalContrast, .sharpen, .reduceNoise:
            guard let filterEdit else { return nil }
            switch value.kind {
            case .exposure: value.exposure = filterEdit.settings.exposure
            case .gradientMap: value.gradientMap = filterEdit.settings.gradientMap
            case .grain: value.grain = filterEdit.settings.grain
            case .blackWhite: value.blackWhite = filterEdit.settings.blackWhite
            case .colorBalance: value.colorBalance = filterEdit.settings.colorBalance
            case .gaussianBlur: value.gaussianRadius = filterEdit.settings.radius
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
        updateAdjustment(id, value: preview ? value : original)
        return true
    }

    /// OK keeps editable settings; Cancel (including the window close button) restores them.
    @discardableResult
    func finishAdjustmentEditing(commit: Bool) -> Bool {
        guard let id = adjustmentEditingID else { return false }
        guard let original = adjustmentOriginal else {
            adjustmentEditingID = nil
            return true
        }
        updateAdjustment(id, value: commit ? (editedAdjustment ?? original) : original)
        levels?.previewTask?.cancel()
        levels?.histogramTask?.cancel()
        filterEdit?.previewTask?.cancel()
        hueSaturationTask?.cancel()
        hueSaturationTask = nil
        hueSaturationPending = nil
        hueSampleMode = nil
        hueTargeting = false
        hueTargetDrag = nil
        levels = nil
        hueSaturation = nil
        filterEdit = nil
        endEdit()
        adjustmentOriginal = nil
        adjustmentEditingID = nil
        canvasFocusRequest += 1
        brushRevision += 1
        return true
    }
}
