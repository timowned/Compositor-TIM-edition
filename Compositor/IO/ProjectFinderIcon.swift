import AppKit

/// A Finder icon for the project package, built from the same flattened image as its saved preview.
@MainActor
enum ProjectFinderIcon {
    @discardableResult
    static func update(at project: URL, preview: Data, badge: NSImage) -> Bool {
        guard let canvas = NSImage(data: preview), canvas.size.width > 0, canvas.size.height > 0 else { return false }
        let pixels = 256
        let side = CGFloat(pixels)
        let scale = side / max(canvas.size.width, canvas.size.height)
        let art = CGSize(width: canvas.size.width * scale, height: canvas.size.height * scale)
        guard let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        context.interpolationQuality = .high
        let frame = CGRect(x: (side - art.width) / 2, y: (side - art.height) / 2,
                           width: art.width, height: art.height)
        canvas.draw(in: frame)
        let badgeSide = side * 0.32
        // Keep the badge legible, including on very wide or very tall canvases.
        let corner = CGRect(x: frame.maxX - badgeSide, y: frame.minY, width: badgeSide, height: badgeSide)
        badge.draw(in: corner)
        NSGraphicsContext.restoreGraphicsState()

        guard let bitmap = context.makeImage() else { return false }
        let image = NSImage(cgImage: bitmap, size: CGSize(width: side, height: side))
        return NSWorkspace.shared.setIcon(image, forFile: project.path)
    }
}
