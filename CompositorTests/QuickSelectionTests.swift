import AppKit
import Testing
@testable import Compositor

@MainActor
struct QuickSelectionTests {
    private func image(width: Int = 120, height: Int = 80) throws -> CGImage {
        let context = try BrushRaster.context(width: width, height: height, mask: false)
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 20, y: 20, width: 30, height: 40))
        context.fill(CGRect(x: 70, y: 20, width: 30, height: 40))
        context.clear(CGRect(x: 105, y: 0, width: 15, height: 80))
        return try #require(context.makeImage())
    }

    private func session() throws -> EditorSession {
        let session = EditorSession()
        session.createDocument(width: 120, height: 80)
        let image = try image()
        session.insert(ImportedImage(image: image, thumbnail: image, name: "Regions"))
        session.selectTool(.wand)
        session.wandMode = .quick
        session.quickSelectionDiameter = 5
        return session
    }

    private func finish(_ session: EditorSession) async throws {
        session.finishQuickSelection()
        let deadline = ContinuousClock.now + .seconds(5)
        while session.quickSelectionStroke != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(session.quickSelectionStroke == nil)
        #expect(session.brushError == nil)
    }

    @Test func brushGrowsToEdgesWithoutSelectingDisconnectedOrTransparentRegions() throws {
        let pixels = try QuickSelectionPixels(image: image(), documentSize: CGSize(width: 120, height: 80), diameter: 5)
        let first = try #require(pixels.grow(along: [CGPoint(x: 35, y: 40)]).path)
        #expect(first.contains(CGPoint(x: 21, y: 21)))
        #expect(first.contains(CGPoint(x: 48, y: 58)))
        #expect(!first.contains(CGPoint(x: 60, y: 40)))
        #expect(!first.contains(CGPoint(x: 80, y: 40)))
        #expect(!first.contains(CGPoint(x: 110, y: 40)))
        let background = try #require(pixels.grow(along: [CGPoint(x: 60, y: 40)]).path)
        #expect(background.contains(CGPoint(x: 60, y: 40)))
        #expect(!background.contains(CGPoint(x: 110, y: 40)))
    }

    @Test func aStrokeAddsSubtractsAndIsOneUndoStep() async throws {
        let session = try session()
        let before = session.history.undoCount
        session.beginQuickSelection(at: CGPoint(x: 35, y: 35), mode: .add)
        session.continueQuickSelection(to: CGPoint(x: 35, y: 50))
        try await finish(session)
        let first = try #require(session.selection)
        #expect(first.path.contains(CGPoint(x: 35, y: 40)))
        #expect(session.history.undoCount == before + 1)

        session.beginQuickSelection(at: CGPoint(x: 80, y: 40), mode: .add)
        try await finish(session)
        #expect(session.selection?.path.contains(CGPoint(x: 35, y: 40)) == true)
        #expect(session.selection?.path.contains(CGPoint(x: 80, y: 40)) == true)
        session.beginQuickSelection(at: CGPoint(x: 35, y: 40), mode: .subtract)
        try await finish(session)
        #expect(session.selection?.path.contains(CGPoint(x: 35, y: 40)) == false)
        #expect(session.selection?.path.contains(CGPoint(x: 80, y: 40)) == true)
        session.undo()
        #expect(session.selection?.path.contains(CGPoint(x: 35, y: 40)) == true)
        session.undo()
        #expect(session.selection == first)
        session.redo()
        #expect(session.selection?.path.contains(CGPoint(x: 80, y: 40)) == true)
    }

    @Test func cancelAndProjectSwitchRejectLateResults() async throws {
        let session = try session()
        let before = session.history.undoCount
        session.beginQuickSelection(at: CGPoint(x: 35, y: 40), mode: .add)
        #expect(!session.canUseHistory)
        #expect(!session.canStartProjectOperation)
        session.cancelQuickSelection()
        try await Task.sleep(for: .milliseconds(30))
        #expect(session.selection == nil)
        #expect(session.history.undoCount == before)
        session.beginQuickSelection(at: CGPoint(x: 35, y: 40), mode: .add)
        session.createDocument(width: 40, height: 30)
        try await Task.sleep(for: .milliseconds(30))
        #expect(session.document?.width == 40)
        #expect(session.selection == nil)
        #expect(session.quickSelectionStroke == nil)
    }

    @Test func allLayersSamplingWorksWithAnEmptyActiveLayer() async throws {
        let session = try session()
        session.addBlankLayer()
        session.beginQuickSelection(at: CGPoint(x: 35, y: 40), mode: .add)
        try await finish(session)
        #expect(session.selection == nil)
        session.quickSelectionSampleAllLayers = true
        session.beginQuickSelection(at: CGPoint(x: 35, y: 40), mode: .add)
        try await finish(session)
        #expect(session.selection?.path.contains(CGPoint(x: 35, y: 40)) == true)
        #expect(session.selection?.path.contains(CGPoint(x: 60, y: 40)) == false)
    }

    @Test func samplerMapsSelectionBackToCanvasPixels() throws {
        let pixels = try QuickSelectionPixels(image: image(), documentSize: CGSize(width: 1200, height: 800), diameter: 50)
        let path = try #require(pixels.grow(along: [CGPoint(x: 350, y: 400)]).path)
        #expect(path.boundingBoxOfPath == CGRect(x: 200, y: 200, width: 300, height: 400))
    }

    @Test func brushGestureAndSizeKeysReachQuickSelectionInsteadOfWandOrMove() async throws {
        let session = try session()
        let view = CanvasView(session: session)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.contentView = view
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        session.viewport.resize(to: view.bounds.size, backingScale: 1, documentSize: session.document?.size)
        view.synchronizeDisplay()
        func event(_ type: NSEvent.EventType, x: CGFloat, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            let point = session.viewport.viewPoint(from: CGPoint(x: x, y: 40), documentSize: CGSize(width: 120, height: 80))
            return try #require(NSEvent.mouseEvent(with: type,
                location: CGPoint(x: point.x, y: view.bounds.height - point.y),
                modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        view.mouseDown(with: try event(.leftMouseDown, x: 35))
        view.mouseDragged(with: try event(.leftMouseDragged, x: 36))
        view.mouseUp(with: try event(.leftMouseUp, x: 36))
        try await finish(session)
        #expect(session.selection?.path.contains(CGPoint(x: 35, y: 40)) == true)
        view.mouseDown(with: try event(.leftMouseDown, x: 35, flags: .option))
        view.mouseUp(with: try event(.leftMouseUp, x: 35, flags: .option))
        try await finish(session)
        #expect(session.selection?.isEmpty == true)

        let diameter = session.quickSelectionDiameter
        let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "]", charactersIgnoringModifiers: "]",
            isARepeat: false, keyCode: 30))
        view.keyDown(with: key)
        #expect(session.quickSelectionDiameter > diameter)
        session.cycleToolMode()
        #expect(session.wandMode == .wand)
    }
}
