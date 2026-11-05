import AppKit
import SwiftUI
import Testing
@testable import Compositor

@MainActor struct AdjustmentsPanelTests {
    @Test func shrinkingSidebarLeavesLayersUsableWithoutChangingPreference() {
        let preference = 420.0
        #expect(AdjustmentsPanelLayout.height(preferred: preference, available: 500) == 272)
        #expect(AdjustmentsPanelLayout.height(preferred: preference, available: 800) == preference)
        #expect(AdjustmentsPanelLayout.height(preferred: .nan, available: 800) == 300)
        #expect(AdjustmentsPanelLayout.height(preferred: -20, available: 800) == 120)
        #expect(AdjustmentsPanelLayout.height(preferred: preference, available: 130) >= 0)
        #expect(AdjustmentsPanelLayout.height(preferred: preference, available: 130) <= 130)
    }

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

    private func pixelSession() throws -> EditorSession {
        let session = EditorSession()
        session.createDocument(width: 20, height: 20)
        let context = try BrushRaster.context(width: 20, height: 20, mask: false)
        let image = try #require(context.makeImage())
        session.insert(ImportedImage(image: image, thumbnail: image, name: "Pixels"))
        return session
    }
}
