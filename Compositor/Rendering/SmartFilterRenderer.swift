import Foundation
import CoreGraphics

nonisolated enum SmartFilterRenderError: LocalizedError {
    case invalidFilter
    var errorDescription: String? { "A Smart Filter has invalid or unsupported settings." }
}

/// Smart Filters run in layer pixels, before masks, effects and compositing. Like filter layers, their
/// output is cropped to the input extent; adding a blur never changes the layer's placement or source pixels.
nonisolated enum SmartFilterRenderer {
    private struct Entry {
        let source: CGImage
        let filters: [SmartFilter]
        let sixteenBit: Bool
        let image: CGImage
        var cost: Int { source.bytesPerRow * source.height + image.bytesPerRow * image.height }
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var entries: [Entry] = []
    /// Includes the retained source backing, so an identifier cannot be reused while its result is cached.
    private static let byteLimit = 128 * 1024 * 1024
    private static let entryLimit = 8

    static func render(image: CGImage, filters: [SmartFilter], sixteenBit: Bool = false) throws -> CGImage {
        guard filters.contains(where: \.enabled) else { return image }
        guard filters.allSatisfy({ $0.adjustment.isValid
            && [.gaussianBlur, .motionBlur, .sharpen, .addNoise, .reduceNoise].contains($0.adjustment.kind) }) else {
            throw SmartFilterRenderError.invalidFilter
        }
        // Serializing cache misses also bounds simultaneous intermediate allocations when canvas and export
        // request the same expensive stack. Failed renders never enter the cache.
        lock.lock()
        defer { lock.unlock() }
        let deep = sixteenBit || image.bitsPerComponent > 8
        if let index = entries.firstIndex(where: { $0.source === image && $0.filters == filters && $0.sixteenBit == deep }) {
            let entry = entries.remove(at: index)
            entries.insert(entry, at: 0)
            return entry.image
        }
        let rendered = try autoreleasepool {
            var output = image
            for filter in filters where filter.enabled {
                output = try deep ? filter.adjustment.applySixteenBit(output) : filter.adjustment.apply(output)
            }
            return output
        }
        let entry = Entry(source: image, filters: filters, sixteenBit: deep, image: rendered)
        if entry.cost <= byteLimit {
            entries.insert(entry, at: 0)
            var total = entries.reduce(0) { $0 + $1.cost }
            while entries.count > entryLimit || total > byteLimit {
                total -= entries.removeLast().cost
            }
        }
        return rendered
    }
}
