import AiruCore
import CoreGraphics
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Compositor

@MainActor @Suite(.serialized)
struct AiruExportTests {
    @Test func defaultsAndProfilesMatchAiru() throws {
        var settings = AiruExportSettings()
        #expect(settings.format == .avif)
        #expect(settings.mode == .superlight)
        #expect(settings.transparentBackground)
        #expect(settings.options.minimumScore == 80)
        #expect(settings.options.pngMode == .superlight)
        #expect(settings.options.resize == nil)
        settings.mode = .airu
        #expect(settings.options.minimumScore == 90)
        #expect(settings.options.pngMode == .airy)
        try settings.options.validate()
    }

    @Test func dimensionsFollowAiruAndRejectInvalidValues() throws {
        var draft = AiruResolutionDraft(baseWidth: 640, baseHeight: 480)
        draft.width = "320"
        var target = try draft.commitDimensions()
        #expect(target.width == 320 && target.height == 240)
        draft.width = ""
        draft.height = "120"
        target = try draft.commitDimensions()
        #expect(target.width == 160 && target.height == 120)
        draft.width = "200"
        target = try draft.commitDimensions()
        #expect(target.width == 200 && target.height == 120)
        draft.width = ""
        draft.height = "60"
        target = try draft.commitDimensions()
        #expect(target.width == 100 && target.height == 60)
        draft.width = "-1"
        #expect(throws: AiruError.self) { try draft.dimensions() }
        draft.width = "65501"
        #expect(throws: AiruError.self) { try draft.dimensions() }
        #expect(throws: AiruError.self) { try ResizeOptions.scale(.nan).dimensions(width: 640, height: 480) }
        let scaled = try ResizeOptions.scale(33.3).dimensions(width: 640, height: 480)
        #expect(scaled.width == 213 && scaled.height == 160)
    }

    @Test(arguments: [AiruExportFormat.jpeg, .png, .avif, .webp])
    func bundledEncodersProduceVerifiedCorrectlySizedImages(_ format: AiruExportFormat) async throws {
        guard AiruExporter.isAvailable else { return }
        let raster = try source()
        var settings = AiruExportSettings()
        settings.format = format
        settings.resize = .resolution(width: 64, height: 48)
        let result = try await AiruExporter.shared.encode(raster, settings: settings)
        #expect(result.format == format)
        #expect(try #require(result.score) >= 80)
        let decoder = try #require(CGImageSourceCreateWithData(result.data as CFData, nil))
        #expect(CGImageSourceGetType(decoder) as String? == format.type.identifier)
        let image = try #require(CGImageSourceCreateImageAtIndex(decoder, 0, nil))
        #expect(image.width == 64 && image.height == 48)
        let rgba = try pixels(image)
        // Top-left is transparent in the source, white only in JPEG. Alpha remains exact elsewhere.
        if format == .jpeg {
            #expect(rgba[0] > 248 && rgba[1] > 248 && rgba[2] > 248 && rgba[3] == 255)
        } else { #expect(rgba[3] == 0) }
        // Encoding never modifies the supplied raster or its resolution.
        #expect(raster.image.width == 96 && raster.image.height == 72)
        #expect(try pixels(raster.image)[3] == 0)
        #expect(raster.resolution == 144)
    }

    @Test func airuPNGIsLossless() async throws {
        guard AiruExporter.isAvailable else { return }
        let raster = try source()
        var settings = AiruExportSettings()
        settings.format = .png
        settings.mode = .airu
        let result = try await AiruExporter.shared.encode(raster, settings: settings)
        let decoder = try #require(CGImageSourceCreateWithData(result.data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(decoder, 0, nil))
        #expect(try pixels(image) == pixels(raster.image))
    }

    @Test func pngCanUseWhiteBackgroundWithoutChangingOtherFormats() async throws {
        guard AiruExporter.isAvailable else { return }
        let raster = try source()
        var settings = AiruExportSettings()
        settings.format = .png
        settings.transparentBackground = false
        let result = try await AiruExporter.shared.encode(raster, settings: settings)
        let decoder = try #require(CGImageSourceCreateWithData(result.data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(decoder, 0, nil))
        let rgba = try pixels(image)
        #expect(rgba[0] == 255 && rgba[1] == 255 && rgba[2] == 255 && rgba[3] == 255)
        #expect(image.width == 96 && image.height == 72)
        // A PNG-only setting never flattens AVIF or WebP when switching formats.
        settings.format = .avif
        let avif = try await AiruExporter.shared.encode(raster, settings: settings)
        let avifDecoder = try #require(CGImageSourceCreateWithData(avif.data as CFData, nil))
        let avifImage = try #require(CGImageSourceCreateImageAtIndex(avifDecoder, 0, nil))
        #expect(try pixels(avifImage)[3] == 0)
    }

    @Test func cancellationStopsCompressionAndRemovesTemporaryFiles() async throws {
        guard AiruExporter.isAvailable else { return }
        let raster = try source()
        let before = try temporaryJobs()
        let task = Task {
            try await AiruExporter.shared.encode(raster, settings: AiruExportSettings()) { update in
                if update.status == .optimizing { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try temporaryJobs() == before)
    }

    private func temporaryJobs() throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)
            .filter { $0.hasPrefix("compositor-airu-") })
    }

    private func source() throws -> ExportRaster {
        let context = try #require(CGContext(data: nil, width: 96, height: 72, bitsPerComponent: 8,
            bytesPerRow: 384, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        for x in 24..<96 {
            context.setFillColor(CGColor(srgbRed: CGFloat(x) / 96, green: 0.4, blue: 0.2, alpha: x < 48 ? 0.5 : 1))
            context.fill(CGRect(x: x, y: 0, width: 1, height: 72))
        }
        return ExportRaster(image: try #require(context.makeImage()), resolution: 144)
    }

    private func pixels(_ image: CGImage) throws -> [UInt8] {
        let context = try #require(CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bytes = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        return Array(UnsafeBufferPointer(start: bytes, count: image.width * image.height * 4))
    }
}
