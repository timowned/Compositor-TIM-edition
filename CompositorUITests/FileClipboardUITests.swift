import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest

final class FileClipboardUITests: XCTestCase {
    @MainActor
    func testFileClipboardCommandsAndPreviewInteroperability() throws {
        continueAfterFailure = false
        let board = NSPasteboard.general
        board.clearContents()
        board.setString("Clipboard text", forType: .string)
        let app = XCUIApplication()
        app.launchArguments = ["-ApplePersistenceIgnoreState", "YES", "-SUEnableAutomaticChecks", "NO"]
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))
        app.menuBars.menuBarItems["File"].click()
        XCTAssertFalse(app.menuItems["Open from Clipboard"].isEnabled)
        XCTAssertFalse(app.menuItems["Copy PNG"].isEnabled)
        XCTAssertFalse(app.menuItems["Copy JPEG"].isEnabled)
        app.typeKey(.escape, modifierFlags: [])

        board.clearContents()
        board.setData(try picture(), forType: .png)
        app.menuBars.menuBarItems["File"].click()
        let open = app.menuItems["Open from Clipboard"]
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == YES"), object: open)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 10), .completed, "menu opening must refresh external pasteboard changes")
        open.click()
        let imported = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "32"), object: app.textFields["transformW"])
        XCTAssertEqual(XCTWaiter.wait(for: [imported], timeout: 10), .completed)
        XCTAssertEqual(app.textFields["transformW"].value as? String, "32")
        XCTAssertEqual(app.textFields["transformH"].value as? String, "20")
        XCTAssertEqual(app.buttons.matching(identifier: "xmark").count, 2, "the original blank tab stays")

        for (command, type) in [("Copy PNG", UTType.png), ("Copy JPEG", UTType.jpeg)] {
            app.activate()
            let count = board.changeCount
            app.menuBars.menuBarItems["File"].click()
            app.menuItems[command].click()
            let written = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                board.changeCount > count && board.data(forType: .init(type.identifier)) != nil
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [written], timeout: 10), .completed)
            let data = try XCTUnwrap(board.data(forType: .init(type.identifier)))
            let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
            XCTAssertEqual(CGImageSourceGetType(source) as String?, type.identifier)
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertEqual(image.width, 32)
            XCTAssertEqual(image.height, 20)

            let preview = XCUIApplication(bundleIdentifier: "com.apple.Preview")
            preview.activate()
            preview.typeKey(.escape, modifierFlags: []) // Dismiss Preview's first-launch Open panel.
            let windows = preview.windows.count
            preview.typeKey("n", modifierFlags: .command)
            let pasted = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in preview.windows.count > windows }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [pasted], timeout: 10), .completed, "Preview accepts \(command)")
            let attachment = XCTAttachment(screenshot: preview.screenshot())
            attachment.name = "Preview after \(command)"
            attachment.lifetime = .keepAlways
            add(attachment)
            preview.typeKey("w", modifierFlags: .command)
            if preview.sheets.firstMatch.waitForExistence(timeout: 1) {
                preview.typeKey("d", modifierFlags: .command) // Discard only this generated test image.
            }
        }
    }

    private func picture() throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: 32, height: 20, bitsPerComponent: 8, bytesPerRow: 128,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 0.5)
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 20))
        return try XCTUnwrap(NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage())).representation(using: .png, properties: [:]))
    }
}
