import AppKit
import XCTest

final class ToolbarHoverTests: XCTestCase {
    @MainActor
    func testHoverLeavesSelectionAndToolbarGeometryUnchanged() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-ApplePersistenceIgnoreState", "YES", "-SUEnableAutomaticChecks", "NO"]
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))

        let move = app.buttons["arrow.up.left.and.arrow.down.right"]
        let lasso = app.buttons["lasso"]
        move.click()
        let frame = lasso.frame
        let idle = lasso.screenshot()
        lasso.hover()
        let hovered = lasso.screenshot()
        keep(idle, name: "Rail idle")
        keep(hovered, name: "Rail hovered")
        XCTAssertEqual(lasso.frame, frame)
        XCTAssertTrue(move.isSelected)
        XCTAssertFalse(lasso.isSelected, "hover must not select a tool")
        XCTAssertGreaterThan(try backgroundBrightness(hovered), try backgroundBrightness(idle) + 0.01)

        let fit = app.buttons["fitCanvas"]
        let actual = app.buttons["actualPixels"]
        let zoomIn = app.buttons["plus.magnifyingglass"]
        let zoomOut = app.buttons["minus.magnifyingglass"]
        XCTAssertFalse(fit.isEnabled)
        let disabled = fit.screenshot()
        fit.hover()
        XCTAssertEqual(try backgroundBrightness(fit.screenshot()), try backgroundBrightness(disabled), accuracy: 0.005)

        app.buttons["createCanvas"].click()
        XCTAssertTrue(fit.isEnabled)
        let status = app.staticTexts["zoomStatus"].value as? String
        for button in [app.buttons["newCanvasToolbar"], fit, actual, zoomIn, zoomOut] {
            let frame = button.frame
            button.hover()
            keep(button.screenshot(), name: "Toolbar hover \(button.identifier)")
            XCTAssertEqual(button.frame, frame)
            XCTAssertEqual(app.staticTexts["zoomStatus"].value as? String, status, "hover must not change zoom")
        }
    }

    /// A patch beside the icon, inside the rounded background and clear of the label.
    private func backgroundBrightness(_ screenshot: XCUIScreenshot) throws -> CGFloat {
        let image = try XCTUnwrap(NSBitmapImageRep(data: screenshot.pngRepresentation))
        let color = try XCTUnwrap(image.colorAt(x: image.pixelsWide / 6, y: image.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        return (color.redComponent + color.greenComponent + color.blueComponent) / 3
    }

    private func keep(_ screenshot: XCUIScreenshot, name: String) {
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
