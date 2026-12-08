import AppKit

/// An ordered, editable operation on a raster layer's original pixels.
nonisolated struct SmartFilter: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var adjustment: LayerAdjustment
    var enabled = true

    static let supportedKinds: [AdjustmentKind] = [.gaussianBlur, .motionBlur, .sharpen, .addNoise, .reduceNoise, .cameraRaw]
    static let maximumCount = 100
    var isValid: Bool { Self.supportedKinds.contains(adjustment.kind) && adjustment.isValid }
    func copy() -> Self { Self(adjustment: adjustment, enabled: enabled) }
}

struct SmartFilterSelection: Equatable {
    var layerID: UUID
    var filterID: UUID
}

struct SmartFilterEditing {
    let documentID: UUID
    let layerID: UUID
    let filterID: UUID
    var originalFilters: [SmartFilter]
    var draft: SmartFilter
    var isNew: Bool
}

struct SmartFilterAssetCacheEntry {
    let source: ImportedImage
    let filters: [SmartFilter]
    let result: ImportedImage

    var retainedBytes: Int {
        var seen = Set<ObjectIdentifier>()
        let images = [source.image, source.thumbnail, source.deep, result.image, result.thumbnail, result.deep].compactMap { $0 }
        return images.reduce(0) { bytes, image in
            bytes + (seen.insert(ObjectIdentifier(image)).inserted ? image.bytesPerRow * image.height : 0)
        }
    }
}

extension EditorSession {
    var canCreateSmartFilter: Bool {
        guard canEditLayers, !isMaskSelected, selectedLayerIDs.count == 1, let layer = activeLayer else { return false }
        return !layer.hasSmartFilters && !layer.isGroup && layer.adjustment == nil
            && layer.shape == nil && layer.text == nil && layer.gifAnimation == nil && layer.movie == nil
    }

    func createSmartFilter() {
        guard canCreateSmartFilter, let id = activeLayerID,
              let index = document?.layers.firstIndex(where: { $0.id == id }) else { return }
        beginEdit("Create Smart Filter")
        document?.layers[index].smartFiltersCreated = true
        endEdit()
        collapsedSmartFilterLayerIDs.remove(id)
    }

    func canAddSmartFilter(_ kind: AdjustmentKind) -> Bool {
        guard (canEditLayers || (dockedAdjustmentTitle != nil && canNavigateLayers)), !isMaskSelected, selectedLayerIDs.count == 1,
              let layer = activeLayer else { return false }
        return SmartFilter.supportedKinds.contains(kind) && layer.asset != nil && !layer.isGroup
            && layer.adjustment == nil && layer.shape == nil && layer.text == nil && layer.gifAnimation == nil && layer.movie == nil
            && layer.smartFilters.count < SmartFilter.maximumCount
    }

    func addSmartFilter(_ kind: AdjustmentKind) {
        guard canAddSmartFilter(kind), let layer = activeLayer else { return }
        if dockedAdjustmentTitle != nil {
            let documentID = document?.id
            requestAdjustmentNavigation { [weak self] in
                guard let self, self.document?.id == documentID, self.activeLayerID == layer.id else { return }
                self.addSmartFilter(kind)
            }
            return
        }
        beginSmartFilter(layer: layer, filter: SmartFilter(adjustment: LayerAdjustment(kind: kind)), isNew: true)
    }

    func editSmartFilter(layerID: UUID, filterID: UUID) {
        guard let layer = document?.layers.first(where: { $0.id == layerID }),
              let filter = layer.smartFilters.first(where: { $0.id == filterID }) else { return }
        if dockedAdjustmentTitle != nil {
            guard canNavigateLayers else { return }
            let documentID = document?.id
            requestAdjustmentNavigation { [weak self] in
                guard let self, self.document?.id == documentID else { return }
                self.editSmartFilter(layerID: layerID, filterID: filterID)
            }
            return
        }
        guard canEditLayers else { return }
        selectLayerTarget(layerID, mask: false)
        beginSmartFilter(layer: layer, filter: filter, isNew: false)
    }

    func openCameraRaw(for layer: ImageLayer) {
        if let filter = layer.smartFilters.first(where: { $0.adjustment.kind == .cameraRaw }) {
            beginSmartFilter(layer: layer, filter: filter, isNew: false)
        } else if layer.smartFilters.count < SmartFilter.maximumCount {
            beginSmartFilter(layer: layer, filter: SmartFilter(adjustment: LayerAdjustment(kind: .cameraRaw)), isNew: true)
        }
    }

    private func beginSmartFilter(layer: ImageLayer, filter: SmartFilter, isNew: Bool) {
        guard let documentID = document?.id, let kind = filter.adjustment.kind.filterKind, let asset = layer.asset else { return }
        do {
            // This source belongs only to the panel. Its identity cannot override the real layer's rendered stack.
            var source = asset
            if kind == .cameraRaw {
                let preceding = isNew ? layer.smartFilters : Array(layer.smartFilters.prefix { $0.id != filter.id })
                if preceding.contains(where: \.enabled) {
                    let deep = try DeepLayer.flattened(asset)
                    let image = try SmartFilterRenderer.render(image: deep ?? asset.image, filters: preceding, sixteenBit: deep != nil)
                    source = deep == nil
                        ? ImportedImage(image: image, thumbnail: try PixelAdjust.thumbnail(of: image), name: layer.name)
                        : try DeepLayer.asset(image, name: layer.name)
                }
            }
            var input = ImageLayer(asset: source, origin: .zero)
            if kind == .cameraRaw { input.transform = layer.transform }
            let seed = isNew ? UInt32.random(in: .min ... .max) : filter.adjustment.resolvedNoiseSeed
            let edit = try FilterEdit(kind: kind, layer: input, selection: nil, settings: filter.adjustment.smartFilterSettings,
                                      growsForBlur: false, seed: seed)
            var draft = filter
            if isNew, draft.adjustment.kind == .addNoise || draft.adjustment.kind == .cameraRaw { draft.adjustment.noiseSeed = edit.seed }
            smartFilterEditing = SmartFilterEditing(documentID: documentID, layerID: layer.id, filterID: filter.id,
                originalFilters: layer.smartFilters, draft: draft, isNew: isNew)
            selectedSmartFilter = SmartFilterSelection(layerID: layer.id, filterID: filter.id)
            collapsedSmartFilterLayerIDs.remove(layer.id)
            filterEdit = edit
            if kind == .cameraRaw { dockedAdjustmentHistoryID = UUID(); dockedAdjustmentRevision += 1 }
            updateFilter(edit.settings, preview: true)
        } catch { brushError = error.localizedDescription }
    }

    /// Standard filters preview until Apply; Camera Raw writes editable metadata as settings change.
    @discardableResult
    func previewSmartFilter(_ settings: FilterSettings, preview: Bool) -> Bool {
        guard var state = smartFilterEditing else { return false }
        guard document?.id == state.documentID,
              let index = document?.layers.firstIndex(where: { $0.id == state.layerID }) else {
            smartFilterEditing = nil; filterEdit = nil
            return true
        }
        state.draft.adjustment.updateSmartFilterSettings(settings)
        if state.draft.adjustment.kind == .cameraRaw {
            if let edit = filterEdit { state.draft.adjustment.cameraRaw = edit.renderSettings().cameraRaw }
            // Merely opening the tab must not dirty a document or append an identity filter.
            if state.isNew && state.draft.adjustment.cameraRaw.isIdentity {
                smartFilterEditing = state
                return true
            }
            var filters = state.originalFilters
            if state.isNew { filters.append(state.draft) }
            else if let i = filters.firstIndex(where: { $0.id == state.filterID }) { filters[i] = state.draft }
            if filters != state.originalFilters {
                beginEdit("Edit Camera Raw")
                document?.layers[index].smartFilters = filters
                endEdit(coalescingID: dockedAdjustmentHistoryID)
                state.originalFilters = filters
                state.isNew = false
            }
            smartFilterEditing = state
            brushRevision += 1
            refreshCanvasPreview?()
            return true
        }
        smartFilterEditing = state
        var filters = state.originalFilters
        if preview {
            var displayed = state.draft
            if let edit = filterEdit, edit.kind == .cameraRaw {
                displayed.adjustment.cameraRaw = edit.renderSettings().cameraRaw
            }
            if state.isNew { filters.append(displayed) }
            else if let i = filters.firstIndex(where: { $0.id == state.filterID }) { filters[i] = displayed }
        }
        document?.layers[index].smartFilters = filters
        brushRevision += 1
        refreshCanvasPreview?()
        return true
    }

    func resetSmartFilter() {
        guard let state = smartFilterEditing, let edit = filterEdit else { return }
        let defaults = LayerAdjustment(kind: state.draft.adjustment.kind).smartFilterSettings
        updateFilter(defaults, preview: edit.preview)
    }

    @discardableResult
    func finishSmartFilter(commit: Bool) -> Bool {
        guard let state = smartFilterEditing else { return false }
        filterEdit?.previewTask?.cancel()
        filterEdit?.cameraRawScopeTask?.cancel()
        if document?.id == state.documentID,
           let index = document?.layers.firstIndex(where: { $0.id == state.layerID }) {
            document?.layers[index].smartFilters = state.originalFilters
            if commit, state.draft.isValid, state.draft.adjustment.kind != .cameraRaw {
                beginEdit(state.isNew ? "Add Smart Filter" : "Edit Smart Filter")
                var filters = state.originalFilters
                if state.isNew { filters.append(state.draft) }
                else if let i = filters.firstIndex(where: { $0.id == state.filterID }) { filters[i] = state.draft }
                document?.layers[index].smartFilters = filters
                endEdit()
            }
        }
        smartFilterEditing = nil
        filterEdit = nil
        selectedSmartFilter = nil
        brushRevision += 1
        refreshCanvasPreview?()
        return true
    }

    func selectSmartFilter(layerID: UUID, filterID: UUID) {
        guard document?.layers.contains(where: { $0.id == layerID && $0.smartFilters.contains(where: { $0.id == filterID }) }) == true else { return }
        if dockedAdjustmentTitle != nil {
            guard canNavigateLayers else { return }
            let documentID = document?.id
            requestAdjustmentNavigation { [weak self] in
                guard let self, self.document?.id == documentID else { return }
                self.selectSmartFilter(layerID: layerID, filterID: filterID)
            }
            return
        }
        guard canEditLayers else { return }
        selectLayerTarget(layerID, mask: false)
        effectSelection = nil
        selectedSmartFilter = SmartFilterSelection(layerID: layerID, filterID: filterID)
    }

    func toggleSmartFilter(layerID: UUID, filterID: UUID) {
        changeSmartFilters(layerID: layerID, name: "Toggle Smart Filter") { filters in
            if let i = filters.firstIndex(where: { $0.id == filterID }) { filters[i].enabled.toggle() }
        }
    }

    func deleteSmartFilter(layerID: UUID, filterID: UUID) {
        changeSmartFilters(layerID: layerID, name: "Delete Smart Filter") { $0.removeAll { $0.id == filterID } }
        if selectedSmartFilter == SmartFilterSelection(layerID: layerID, filterID: filterID) { selectedSmartFilter = nil }
    }

    /// `to` is the final index in the ordered stack after removing the dragged operation.
    func moveSmartFilter(layerID: UUID, filterID: UUID, to: Int) {
        changeSmartFilters(layerID: layerID, name: "Move Smart Filter") { filters in
            guard let i = filters.firstIndex(where: { $0.id == filterID }), filters.indices.contains(to) else { return }
            let moved = filters.remove(at: i)
            filters.insert(moved, at: to)
        }
    }

    private func changeSmartFilters(layerID: UUID, name: String, change: (inout [SmartFilter]) -> Void) {
        guard canEditLayers, let index = document?.layers.firstIndex(where: { $0.id == layerID }) else { return }
        beginEdit(name)
        change(&document!.layers[index].smartFilters)
        endEdit()
        brushRevision += 1
        refreshCanvasPreview?()
    }

    /// A derivative for canvas sampling. Save, copy, history and pixel tools keep using `displayedAsset`.
    func smartFilteredAsset(for layer: ImageLayer, source: ImportedImage) -> ImportedImage? {
        guard layer.smartFilters.contains(where: \.enabled) else { return source }
        if let cached = smartFilterAssetCache[layer.id], cached.source.image === source.image,
           cached.source.deep === source.deep, cached.filters == layer.smartFilters { return cached.result }
        do {
            let deep = DeepLayer.canvasImage(source)
            guard source.deep == nil || deep != nil else { throw ExportError.render }
            let rendered = try SmartFilterRenderer.render(image: deep ?? source.image, filters: layer.smartFilters, sixteenBit: deep != nil)
            let image = deep == nil ? rendered : try DeepLayer.dithered(rendered)
            let result = ImportedImage(image: image, thumbnail: image, name: source.name, deep: deep == nil ? nil : rendered)
            let entry = SmartFilterAssetCacheEntry(source: source, filters: layer.smartFilters, result: result)
            let limit = 128 * 1024 * 1024
            // A replacement must release the previous derivative even when this one is too large to cache.
            smartFilterAssetCache.removeValue(forKey: layer.id)
            if entry.retainedBytes <= limit {
                let retained = smartFilterAssetCache.values.reduce(0) { $0 + $1.retainedBytes }
                if smartFilterAssetCache.count >= 8 || retained + entry.retainedBytes > limit {
                    smartFilterAssetCache.removeAll()
                }
                smartFilterAssetCache[layer.id] = entry
            }
            return result
        } catch {
            if brushError != error.localizedDescription { brushError = error.localizedDescription }
            return nil
        }
    }
}

private extension LayerAdjustment {
    var smartFilterSettings: FilterSettings {
        var settings = filterLayer.applied(to: FilterSettings())
        settings.radius = gaussianRadius
        settings.preserveTransparency = blurPreserveTransparency ?? false
        settings.angle = resolvedMotionAngle
        settings.distance = resolvedMotionDistance
        settings.amount = resolvedNoiseAmount
        settings.gaussian = resolvedNoiseGaussian
        settings.monochromatic = resolvedNoiseMonochromatic
        settings.cameraRaw = cameraRaw
        return settings
    }

    mutating func updateSmartFilterSettings(_ settings: FilterSettings) {
        switch kind {
        case .cameraRaw: cameraRaw = settings.cameraRaw
        case .gaussianBlur:
            gaussianRadius = settings.radius
            blurPreserveTransparency = settings.preserveTransparency
        case .motionBlur: resolvedMotionAngle = settings.angle; resolvedMotionDistance = settings.distance
        case .addNoise:
            resolvedNoiseAmount = settings.amount
            resolvedNoiseGaussian = settings.gaussian
            resolvedNoiseMonochromatic = settings.monochromatic
        case .sharpen: filterLayer.sharpen = SharpenLayerSettings(settings)
        case .reduceNoise: filterLayer.reduceNoise = ReduceNoiseLayerSettings(settings)
        default: break
        }
    }
}
