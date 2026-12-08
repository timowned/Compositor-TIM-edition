import AppKit
import SwiftUI
import Testing
@testable import Compositor

@MainActor struct AdjustmentsPanelTests {
    @Test(arguments: [261.0, 372.0])
    func levelsControlsFitSidebar(_ width: Double) {
        let session = EditorSession()
        let host = NSHostingView(rootView: LevelsSheet(session: session, docked: true).fixedSize())
        #expect(host.fittingSize.width <= width, "Levels needs \(host.fittingSize.width) points")
    }

    @Test(arguments: [261.0, 372.0])
    func hueControlsFitSidebarWithSpectrumAndSampling(_ width: Double) throws {
        let session = try pixelSession()
        session.beginHueSaturation()
        var settings = HueSaturationSettings()
        settings.range = .reds
        session.updateHueSaturation(settings, preview: false)
        let host = NSHostingView(rootView: HueSaturationSheet(session: session, docked: true).fixedSize())
        #expect(host.fittingSize.width <= width, "Hue/Saturation needs \(host.fittingSize.width) points")
        session.cancelHueSaturation()
    }

    @Test(arguments: [FilterKind.curves, .exposure, .gradientMap, .grain, .blackWhite, .colorBalance], [261.0, 372.0])
    func standardFilterControlsFitSidebar(_ kind: FilterKind, _ width: Double) throws {
        let session = try pixelSession()
        session.beginFilter(kind)
        let host = NSHostingView(rootView: FilterSheet(session: session, docked: true).fixedSize())
        #expect(host.fittingSize.width <= width, "\(kind.rawValue) needs \(host.fittingSize.width) points")
        session.cancelFilter()
    }

    @Test func openingAdjustmentsSelectsTheirTabAndManualLayersChoiceKeepsEditor() throws {
        let session = try pixelSession()
        #expect(!session.showsAdjustmentTab)
        session.beginLevels()
        #expect(session.showsAdjustmentTab && session.levels != nil)
        session.showsAdjustmentTab = false
        #expect(session.levels != nil)
        session.cancelLevels()
        session.beginHueSaturation()
        #expect(session.showsAdjustmentTab && session.hueSaturation != nil)
        session.cancelHueSaturation()
        session.showsAdjustmentTab = false
        session.beginFilter(.curves)
        #expect(session.showsAdjustmentTab && session.filterEdit?.kind == .curves)
        session.cancelFilter()
    }

    @Test func adjustmentLayerOpensTabAndProjectsKeepIndependentTabChoices() throws {
        let first = try pixelSession()
        let second = try pixelSession()
        first.addAdjustment(.curves)
        #expect(first.showsAdjustmentTab)
        #expect(!second.showsAdjustmentTab)
        first.showsAdjustmentTab = false
        #expect(first.adjustmentEditingID != nil)
    }

    @Test func anotherAdjustmentCanBeAddedFromTheSharedFooter() async throws {
        let session = try pixelSession()
        session.beginLevels()
        session.showsAdjustmentTab = false
        session.addAdjustment(.curves)
        for _ in 0..<100 where session.adjustmentNavigationPending { await Task.yield() }
        #expect(session.activeLayer?.adjustment?.kind == .curves)
        #expect(session.showsAdjustmentTab)
    }

    @Test func switchingToLayersUnlocksControlsWithoutChangingSelection() async throws {
        let session = try pixelSession()
        session.addAdjustment(.curves)
        let id = try #require(session.activeLayerID)
        await session.beginAdjustmentEditing(id)
        let adjustment = try #require(session.activeLayer?.adjustment)
        session.showLayersTab()
        for _ in 0..<100 where session.adjustmentNavigationPending { await Task.yield() }
        #expect(!session.showsAdjustmentTab)
        #expect(session.canEditLayers)
        #expect(session.canToggleClippingMask(id))
        #expect(session.activeLayerID == id)
        #expect(session.activeLayer?.adjustment == adjustment)
        session.showAdjustmentsTab()
        #expect(session.adjustmentEditingID == id)
    }

    @Test(arguments: [AdjustmentKind.curves, .levels, .hsv, .colorFill])
    func clippingReloadsTheMountedAdjustmentEditor(_ kind: AdjustmentKind) async throws {
        let session = try pixelSession()
        let base = try #require(session.activeLayerID)
        let host = NSHostingView(rootView: AdjustmentsSidebar(session: session, width: 320))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 320, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }

        func waitForEditor() async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while session.adjustmentOriginal == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(session.adjustmentOriginal?.kind == kind)
        }

        session.addAdjustment(kind)
        let id = try #require(session.activeLayerID)
        try await waitForEditor()
        let adjustment = try #require(session.activeLayer?.adjustment)
        for clipped in [true, false, true] {
            session.toggleClippingMask(id)
            let deadline = ContinuousClock.now + .seconds(3)
            while session.adjustmentNavigationPending, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try await waitForEditor()
            #expect(session.activeLayerID == id)
            #expect(session.showsAdjustmentTab)
            #expect(session.activeLayer?.maskSourceID == (clipped ? base : nil))
            #expect(session.activeLayer?.adjustment == adjustment)
            #expect(kind == .colorFill || session.levels != nil || session.hueSaturation != nil || session.filterEdit != nil)
        }
    }

    @Test func newAdjustmentCanBeClippedWithoutReselectingIt() async throws {
        let session = try pixelSession()
        let base = try #require(session.activeLayerID)
        session.addAdjustment(.curves)
        let id = try #require(session.activeLayerID)
        await session.beginAdjustmentEditing(id)
        #expect(session.canToggleClippingMask(id))
        session.toggleClippingMask(id)
        for _ in 0..<100 where session.adjustmentNavigationPending { await Task.yield() }
        #expect(session.activeLayerID == id)
        #expect(session.activeLayer?.maskSourceID == base)
    }

    private func pixelSession() throws -> EditorSession {
        let session = EditorSession()
        session.createDocument(width: 20, height: 20)
        let context = try BrushRaster.context(width: 20, height: 20, mask: false)
        let image = try #require(context.makeImage())
        session.insert(ImportedImage(image: image, thumbnail: image, name: "Pixels"))
        return session
    }
}
