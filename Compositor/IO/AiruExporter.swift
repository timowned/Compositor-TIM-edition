import AiruCore
import CoreGraphics
import Foundation
import UniformTypeIdentifiers

nonisolated enum AiruExportFormat: String, CaseIterable, Sendable {
    case jpeg = "JPEG", png = "PNG", avif = "AVIF", webp = "WebP"

    var output: OutputFormat { OutputFormat(rawValue: rawValue.lowercased())! }
    var fileExtension: String { output.imageFormat!.fileExtension }
    var type: UTType { UTType(filenameExtension: fileExtension) ?? .data }
}

nonisolated enum AiruExportMode: String, CaseIterable, Sendable {
    case airu = "Airu", superlight = "Superlight"
}

nonisolated struct AiruExportSettings: Sendable {
    var format: AiruExportFormat = .avif
    var mode: AiruExportMode = .superlight
    var transparentBackground = true
    var resize: ResizeOptions = .scale(100)

    var options: OptimizationOptions {
        var result = OptimizationOptions(format: format.output, minimumScore: mode == .superlight ? 80 : 90,
                                         pngMode: mode == .superlight ? .superlight : .airy)
        result.resize = resize == .scale(100) ? nil : resize
        return result
    }
}

/// Airu's resolution draft: one explicit side keeps proportions; two request an exact, centered crop.
nonisolated struct AiruResolutionDraft {
    var width = ""
    var height = ""
    var baseWidth: Int
    var baseHeight: Int

    mutating func commitDimensions() throws -> (width: Int, height: Int) {
        let target = try dimensions()
        if !width.isEmpty && !height.isEmpty {
            baseWidth = target.width
            baseHeight = target.height
        }
        return target
    }

    func dimensions() throws -> (width: Int, height: Int) {
        func parse(_ text: String) throws -> Int? {
            if text.trimmingCharacters(in: .whitespaces).isEmpty { return nil }
            guard let value = Int(text), (1...65500).contains(value) else {
                throw AiruError("invalidDimensions", "Resolution must contain positive whole pixels")
            }
            return value
        }
        let w = try parse(width), h = try parse(height)
        let target: (Int, Int)
        switch (w, h) {
        case (let w?, let h?): target = (w, h)
        case (let w?, nil): target = (w, max(1, Int((Double(w) * Double(baseHeight) / Double(baseWidth)).rounded())))
        case (nil, let h?): target = (max(1, Int((Double(h) * Double(baseWidth) / Double(baseHeight)).rounded())), h)
        case (nil, nil): target = (baseWidth, baseHeight)
        }
        try ResizeOptions.resolution(width: target.0, height: target.1).validate()
        return target
    }
}

nonisolated struct AiruExportResult: Sendable {
    let data: Data
    let format: AiruExportFormat
    let score: Double?
}

/// Uses Airu's measured candidate search and its bundled tools, with Compositor's existing merged renderer.
actor AiruExporter {
    static let shared = AiruExporter()

    nonisolated static var isAvailable: Bool {
        #if arch(arm64)
        if #available(macOS 27, *) { return true }
        #endif
        return false
    }

    func encode(_ raster: ExportRaster, settings: AiruExportSettings,
                progress: ProgressHandler? = nil) async throws -> AiruExportResult {
        guard Self.isAvailable else {
            throw AiruError("unsupportedPlatform", "Airu’s bundled encoders require Apple Silicon and macOS 27 or later.")
        }
        try settings.options.validate()
        _ = try settings.resize.dimensions(width: raster.image.width, height: raster.image.height)
        try Task.checkCancellation()
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("compositor-airu-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        // JPEG has no alpha, matching the regular export's white matte. All other formats retain alpha.
        let source: ExportRaster
        if settings.format == .jpeg || (settings.format == .png && !settings.transparentBackground) {
            let image = try await ImageExporter.shared.flattened(raster, over: CGColor(gray: 1, alpha: 1))
            source = ExportRaster(image: image, resolution: raster.resolution)
        } else { source = raster }
        let input = work.appendingPathComponent("canvas.png")
        let png = try await ImageExporter.shared.pngData(source)
        try png.write(to: input, options: .atomic)
        try Task.checkCancellation()
        guard let resources = Bundle.main.resourceURL else { throw ExportError.encode }
        let engine = CompressionEngine(tools: Toolchain(directory: resources.appendingPathComponent("Encoders")),
                                       cache: CompressionCache(root: work.appendingPathComponent("cache")))
        let result = try await engine.prepare(input, options: settings.options, progress: progress)
        try Task.checkCancellation()
        return AiruExportResult(data: try Data(contentsOf: result.cachedFileURL), format: settings.format,
                                score: result.perceptualScore)
    }
}
