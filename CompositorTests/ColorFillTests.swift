import AppKit
import CoreImage
import Testing
@testable import Compositor

@MainActor
struct ColorFillTests {
    @Test func fillCoversAnEmptyCanvasAndCanBeEditedWithUndo() async throws {
        let session = EditorSession()
        session.createDocument(width: 2, height: 2)
        session.foregroundColor = PaletteColor(red: 1, green: 0, blue: 0)
        session.addAdjustment(.colorFill)
        let id = try #require(session.activeLayerID)
        await session.beginAdjustmentEditing(id)
        #expect(session.showsAdjustmentTab)
        #expect(session.dockedAdjustmentTitle == "Color Fill")
        #expect(session.adjustmentOriginal?.kind == .colorFill)
        #expect(try await AdjustmentLayerTests().rendered(session) == Array(repeating: [UInt8(255), 0, 0, 255], count: 4).flatMap { $0 })
        let before = session.history.undoCount
        session.setColorFill(PaletteColor(red: 0, green: 1, blue: 0), layerID: id, documentID: session.document?.id)
        session.setColorFill(PaletteColor(red: 0, green: 0, blue: 1), layerID: id, documentID: session.document?.id)
        #expect(session.history.undoCount == before + 1)
        #expect(try await AdjustmentLayerTests().rendered(session) == Array(repeating: [UInt8(0), 0, 255, 255], count: 4).flatMap { $0 })
        session.undo()
        #expect(session.activeLayer?.adjustment?.colorFill == AdjustmentColor(red: 1, green: 0, blue: 0))
        session.redo()
        #expect(session.activeLayer?.adjustment?.colorFill == AdjustmentColor(red: 0, green: 0, blue: 1))
        session.requestAdjustmentEditing(id)
        await session.beginAdjustmentEditing(id)
        #expect(session.adjustmentOriginal?.colorFill == AdjustmentColor(red: 0, green: 0, blue: 1))
    }

    @Test func fillRespectsOpacityMasksAndClipping() async throws {
        let session = EditorSession()
        session.createDocument(width: 2, height: 2)
        session.insert(try AdjustmentLayerTests().image(.white, alpha: [255, 0, 255, 0]))
        session.foregroundColor = PaletteColor(red: 1, green: 0, blue: 0)
        session.addAdjustment(.colorFill)
        let id = try #require(session.activeLayerID)
        await session.beginAdjustmentEditing(id)
        _ = session.finishAdjustmentEditing(commit: true)
        session.document?.layers[1].opacity = 0.5
        let faded = try await AdjustmentLayerTests().rendered(session)
        #expect(abs(Int(faded[7]) - 128) <= 1)
        session.document?.layers[1].opacity = 1
        session.toggleClippingMask(id)
        let clipped = try await AdjustmentLayerTests().rendered(session)
        #expect(Array(clipped[0..<4]) == [255, 0, 0, 255])
        #expect(clipped[7] == 0)
        session.document?.layers[1].mask = LayerMask.solid(revealing: false)
        #expect(try await AdjustmentLayerTests().rendered(session) == [255,255,255,255, 0,0,0,0, 255,255,255,255, 0,0,0,0])
    }

    @Test func nativeProjectPreservesColorAndRejectsAnOlderVersionDeclaration() async throws {
        let session = EditorSession()
        session.createDocument(width: 2, height: 2)
        session.foregroundColor = PaletteColor(red: 0.2, green: 0.4, blue: 0.6)
        session.addAdjustment(.colorFill)
        let snapshot = try #require(session.projectSnapshot())
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ColorFill-\(UUID()).comp")
        defer { try? FileManager.default.removeItem(at: url) }
        try await ProjectStore.shared.save(snapshot, to: url)
        let loaded = try await ProjectStore.shared.load(from: url)
        #expect(loaded.manifest.layers.last?.adjustment?.colorFill == AdjustmentColor(red: 0.2, green: 0.4, blue: 0.6))
        #expect(loaded.images.isEmpty)
        var olderManifest = snapshot.manifest
        olderManifest.version = 23
        let older = ProjectSnapshot(manifest: olderManifest, images: snapshot.images, masks: snapshot.masks)
        do {
            try await ProjectStore.shared.save(older, to: url)
            Issue.record("Color Fill cannot declare format 23")
        } catch ProjectError.invalid {}
    }

    @Test func pickerCannotApplyToAnotherDocument() async throws {
        let session = EditorSession()
        session.createDocument(width: 2, height: 2)
        session.addAdjustment(.colorFill)
        let id = try #require(session.activeLayerID)
        let originalDocument = session.document?.id
        await session.beginAdjustmentEditing(id)
        session.createDocument(width: 3, height: 3)
        let before = session.document
        session.setColorFill(.white, layerID: id, documentID: originalDocument)
        #expect(session.document == before)
    }

    @Test func gpuFillIncludesTransparentPixelsAtTheMappedCanvasExtent() throws {
        var adjustment = LayerAdjustment(kind: .colorFill)
        adjustment.colorFill = AdjustmentColor(red: 0, green: 1, blue: 0)
        let mapping = CGAffineTransform(translationX: 8, y: 9).scaledBy(x: 2, y: 2)
        let output = try #require(GPUAdjustment.apply(adjustment, to: CIImage.empty(), scale: 2, mapping: mapping,
                                                    document: CGSize(width: 2, height: 3)))
        #expect(output.extent == CGRect(x: 8, y: 9, width: 4, height: 6))
        let image = try #require(CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])
            .createCGImage(output, from: output.extent))
        #expect(try AdjustmentLayerTests().pixels(image).prefix(4) == [0, 255, 0, 255])
    }
}
