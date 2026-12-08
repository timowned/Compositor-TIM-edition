import AppKit

/// Mutable pixel buffers are used only by the stroke's serial background jobs.
nonisolated final class QuickSelectionPixels: @unchecked Sendable {
    private let context: CGContext
    private var mask: [UInt8]
    private let scaleX: CGFloat
    private let scaleY: CGFloat
    private var lastPoint: CGPoint?
    private let radius: CGFloat
    private let basePath: CGPath?
    private let mode: SelectionMode

    init(image: CGImage, documentSize: CGSize, diameter: CGFloat,
         basePath: CGPath? = nil, mode: SelectionMode = .replace) throws {
        guard documentSize.width > 0, documentSize.height > 0, diameter.isFinite,
              (1...1000).contains(diameter) else { throw ProjectError.tooLarge }
        context = try BrushRaster.context(width: image.width, height: image.height, mask: false)
        BrushRaster.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height),
                         mask: false, context: context)
        mask = [UInt8](repeating: 0, count: image.width * image.height)
        scaleX = CGFloat(image.width) / documentSize.width
        scaleY = CGFloat(image.height) / documentSize.height
        radius = max(0.5, diameter * min(scaleX, scaleY) / 2)
        self.basePath = basePath
        self.mode = mode
    }

    func grow(along points: [CGPoint]) throws -> QuickSelectionResult {
        guard let bytes = context.data else { throw ExportError.render }
        var changed = false
        func dab(_ point: CGPoint) throws {
            try Task.checkCancellation()
            let count = mask.withUnsafeMutableBufferPointer {
                quick_selection_dab(bytes.assumingMemoryBound(to: UInt8.self), context.width, context.height,
                                    context.bytesPerRow, point.x, point.y, radius, $0.baseAddress)
            }
            if count < 0 { throw MagicWand.Failure.memory }
            if count > 0 { changed = true }
        }
        for documentPoint in points {
            let point = CGPoint(x: documentPoint.x * scaleX, y: documentPoint.y * scaleY)
            if let lastPoint {
                let distance = hypot(point.x - lastPoint.x, point.y - lastPoint.y)
                let steps = max(1, Int(ceil(distance / max(0.5, radius / 2))))
                for step in 1...steps {
                    let fraction = CGFloat(step) / CGFloat(steps)
                    try dab(CGPoint(x: lastPoint.x + (point.x - lastPoint.x) * fraction,
                                    y: lastPoint.y + (point.y - lastPoint.y) * fraction))
                }
            } else { try dab(point) }
            lastPoint = point
        }
        guard changed else { return QuickSelectionResult(path: nil) }
        guard let outline = try MagicWand.outline(of: mask, width: context.width, height: context.height) else {
            return QuickSelectionResult(path: nil)
        }
        var transform = CGAffineTransform(scaleX: 1 / scaleX, y: 1 / scaleY)
        guard let path = outline.copy(using: &transform) else { throw ExportError.render }
        let combined: CGPath
        switch mode {
        case .replace: combined = path
        case .add: combined = basePath.map { $0.union(path, using: .winding) } ?? path
        case .subtract: combined = basePath.map { $0.subtracting(path, using: .winding) } ?? CGMutablePath()
        }
        return QuickSelectionResult(path: combined)
    }
}

nonisolated struct QuickSelectionResult: @unchecked Sendable {
    let path: CGPath?
}

final class QuickSelectionStroke {
    let documentID: UUID
    let original: DocumentSelection?
    let mode: SelectionMode
    let antialiased: Bool
    let pixels: QuickSelectionPixels
    var pending: [CGPoint] = []
    var task: Task<Void, Never>?
    var renderTask: Task<QuickSelectionResult, Error>?
    var finished = false

    init(documentID: UUID, original: DocumentSelection?, mode: SelectionMode,
         antialiased: Bool, pixels: QuickSelectionPixels) {
        self.documentID = documentID
        self.original = original
        self.mode = mode
        self.antialiased = antialiased
        self.pixels = pixels
    }
}

extension EditorSession {
    var isQuickSelection: Bool { tool == .wand && wandMode == .quick }
    var usesBrushSizeKeys: Bool { tool.isBrushTool || isQuickSelection }

    func changeSelectionBrushSize(increase: Bool) {
        let current = quickSelectionDiameter
        let step: CGFloat = current < 10 ? 1 : current < 100 ? 5 : 25
        quickSelectionDiameter = min(1000, max(1, current + (increase ? step : -step)))
    }

    func beginQuickSelection(at point: CGPoint, mode: SelectionMode) {
        guard isQuickSelection, canEditSelection, let document,
              point.x.isFinite, point.y.isFinite,
              CGRect(origin: .zero, size: document.size).contains(point),
              let image = selectionSample(document, sampleAllLayers: quickSelectionSampleAllLayers,
                                          maxDimension: 1536) else { return }
        do {
            let pixels = try QuickSelectionPixels(image: image, documentSize: document.size,
                                                  diameter: quickSelectionDiameter, basePath: selection?.path, mode: mode)
            quickSelectionStroke = QuickSelectionStroke(documentID: document.id, original: selection,
                mode: mode, antialiased: selectionAntialiased, pixels: pixels)
            continueQuickSelection(to: point)
        } catch { brushError = error.localizedDescription }
    }

    func continueQuickSelection(to point: CGPoint) {
        guard let stroke = quickSelectionStroke, !stroke.finished, let document,
              point.x.isFinite, point.y.isFinite else { return }
        // Bound off-canvas events so dragging beyond a window cannot queue an enormous segment.
        let radius = quickSelectionDiameter / 2
        stroke.pending.append(CGPoint(x: min(document.size.width + radius, max(-radius, point.x)),
                                      y: min(document.size.height + radius, max(-radius, point.y))))
        guard stroke.task == nil else { return }
        stroke.task = Task { @MainActor [weak self, weak stroke] in
            guard let self, let stroke else { return }
            do {
                while !stroke.pending.isEmpty {
                    let points = stroke.pending
                    stroke.pending.removeAll(keepingCapacity: true)
                    let pixels = stroke.pixels
                    let render = Task.detached(priority: .userInitiated) { try pixels.grow(along: points) }
                    stroke.renderTask = render
                    let result = try await render.value
                    guard !Task.isCancelled, self.quickSelectionStroke === stroke,
                          self.document?.id == stroke.documentID else { return }
                    stroke.renderTask = nil
                    if let path = result.path {
                        self.document?.selection = DocumentSelection(path: path, antialiased: stroke.antialiased)
                        self.showsSelectionEdges = true
                    }
                }
                stroke.task = nil
                if stroke.finished { self.completeQuickSelection(stroke) }
            } catch {
                guard self.quickSelectionStroke === stroke else { return }
                self.cancelQuickSelection()
                if !(error is CancellationError) { self.brushError = error.localizedDescription }
            }
        }
    }

    func finishQuickSelection() {
        guard let stroke = quickSelectionStroke else { return }
        stroke.finished = true
        if stroke.task == nil { completeQuickSelection(stroke) }
    }

    private func completeQuickSelection(_ stroke: QuickSelectionStroke) {
        guard quickSelectionStroke === stroke else { return }
        let result = selection
        quickSelectionStroke = nil
        guard document?.id == stroke.documentID else { return }
        document?.selection = stroke.original
        setSelection(result, name: "Quick Selection")
        if stroke.mode == .replace { quickSelectionModeChoice = .add }
    }

    func cancelQuickSelection() {
        guard let stroke = quickSelectionStroke else { return }
        stroke.task?.cancel()
        stroke.renderTask?.cancel()
        quickSelectionStroke = nil
        if document?.id == stroke.documentID { document?.selection = stroke.original }
    }
}
