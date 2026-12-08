import AppKit
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Compositor

@MainActor struct FileClipboardTests {
    private func image(bits: Int = 8) throws -> CGImage {
        let context = try #require(CGContext(data: nil, width: 32, height: 20, bitsPerComponent: bits,
            bytesPerRow: 32 * 4 * bits / 8, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | (bits == 16 ? CGBitmapInfo.byteOrder16Little.rawValue : 0)))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 0.5)
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 20))
        return try #require(context.makeImage())
    }
    private func encoded(_ type: UTType, bits: Int = 8) throws -> Data {
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try image(bits: bits), [
            kCGImagePropertyDPIWidth: 300, kCGImagePropertyDPIHeight: 300
        ] as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }
    private func pixel(_ image: CGImage, x: Int) throws -> [Int] {
        let context = try #require(CGContext(data: nil, width: 32, height: 20, bitsPerComponent: 8, bytesPerRow: 128,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: 32, height: 20))
        let bytes = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        return (0..<4).map { Int(bytes[(10 * 32 + x) * 4 + $0]) }
    }
    @Test(arguments: [UTType.png, .jpeg, .tiff])
    func opensNativePixelsInANewTabWithoutChangingCurrentDocument(type: UTType) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setData(try encoded(type), forType: .init(type.identifier))
        let workspace = ProjectWorkspace()
        let original = workspace.current
        original.session.createDocument(width: 300, height: 200, emptyLayer: true)
        let before = original.session.document
        let revision = original.session.history.currentRevision
        #expect(ClipboardImage.data(from: board) != nil)
        #expect(await workspace.openFromClipboard(board))
        #expect(workspace.tabs.count == 2 && workspace.current !== original)
        #expect(original.session.document == before && original.session.history.currentRevision == revision)
        let document = try #require(workspace.current.session.document)
        #expect(document.width == 32 && document.height == 20 && document.layers.count == 1)
        #expect(abs(document.resolution - 300) < 0.1)
        #expect(document.layers[0].asset != nil && document.layers[0].transform.origin == .zero)
        if type != .jpeg { #expect(try pixel(try #require(document.layers[0].asset?.image), x: 24)[3] == 0) }
    }
    @Test func preservesDeepPixelsAndEvenTheEmptyOriginalTab() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setData(try encoded(.png, bits: 16), forType: .png)
        let workspace = ProjectWorkspace(), original = workspace.current
        #expect(await workspace.openFromClipboard(board))
        #expect(workspace.tabs.count == 2 && original.session.document == nil)
        #expect(workspace.current.session.activeLayer?.asset?.deep?.bitsPerComponent == 16)
    }
    @Test func emptyAndInvalidClipboardNeverCreateATab() async {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let workspace = ProjectWorkspace(), original = workspace.current
        for data in [Data(), Data("not an image".utf8)] {
            board.clearContents(); board.setData(data, forType: .png)
            #expect(ClipboardImage.data(from: board) == nil)
            #expect(await !workspace.openFromClipboard(board))
            #expect(workspace.tabs.count == 1 && workspace.current === original)
        }
    }
    @Test func truncatedPreferredImageFallsBackToValidTIFF() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let truncated = try encoded(.png).prefix(64)
        board.setData(Data(truncated), forType: .png)
        #expect(ClipboardImage.data(from: board) == nil)
        board.setData(try encoded(.tiff), forType: .tiff)
        let data = try #require(ClipboardImage.data(from: board))
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        #expect(CGImageSourceGetType(source) as String? == UTType.tiff.identifier)
    }
    @Test func unfinishedTransformDisablesCopyWithoutChangingEitherClipboardOrDocument() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("Keep this", forType: .string)
        let session = EditorSession()
        session.insert(ImportedImage(image: try image(), thumbnail: try image(), name: "Red"))
        session.beginTransform()
        #expect(session.transformEdit != nil)
        let before = session.document
        #expect(!session.canCopyCanvas)
        #expect(await !session.copyCanvas(.png, to: board))
        #expect(session.document == before && session.transformEdit != nil)
        #expect(board.string(forType: .string) == "Keep this")
    }
    @Test(arguments: [CanvasClipboardFormat.png, .jpeg])
    func copiesEntireCanvasIgnoringSelectionAndProducesAMacOSImage(format: CanvasClipboardFormat) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let session = EditorSession()
        session.insert(ImportedImage(image: try image(), thumbnail: try image(), name: "Half red"))
        session.document?.resolution = 300
        session.applySelection(CGPath(rect: CGRect(x: 1, y: 1, width: 2, height: 2), transform: nil), mode: .replace, name: "Select")
        let before = session.document, selection = session.selection
        let revision = session.history.currentRevision
        #expect(await session.copyCanvas(format, to: board))
        let type: NSPasteboard.PasteboardType = .init(format == .png ? UTType.png.identifier : UTType.jpeg.identifier)
        let data = try #require(board.data(forType: type))
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        #expect(CGImageSourceGetType(source) as String? == (format == .png ? UTType.png.identifier : UTType.jpeg.identifier))
        let copied = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(copied.width == 32 && copied.height == 20)
        #expect(NSImage(pasteboard: board) != nil)
        let right = try pixel(copied, x: 24), left = try pixel(copied, x: 8)
        if format == .png {
            #expect(right[3] == 0 && abs(left[3] - 128) <= 1)
        } else {
            #expect(right.allSatisfy { $0 >= 250 })
            #expect(left[0] >= 250 && abs(left[1] - 127) < 8 && abs(left[2] - 127) < 8)
        }
        #expect(session.document == before && session.selection == selection && session.history.currentRevision == revision)
    }
}
