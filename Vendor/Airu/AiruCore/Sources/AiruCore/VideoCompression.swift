import Foundation
import AVFoundation
import Darwin

public enum VideoContainer: String, Codable, Sendable, CaseIterable {
    case mp4, mkv, webm
    public var label: String { self == .webm ? "WebM" : rawValue.uppercased() }
    public var handBrakeFormat: String { "av_" + rawValue }
}
public enum VideoProfile: String, Codable, Sendable, CaseIterable { case airy, superlight }
public struct VideoOptions: Codable, Sendable, Equatable {
    public var profile: VideoProfile
    public var fps: Double?
    public var container: VideoContainer?
    public var format: VideoContainer { container ?? .mp4 }
    public init(profile: VideoProfile = .airy, fps: Double? = nil, container: VideoContainer = .mp4) { self.profile = profile; self.fps = fps; self.container = container }
    public var rfCandidates: [Double] { [format == .webm ? (profile == .airy ? 34.5 : 43) : (profile == .airy ? 22 : 24)] }
    public var handBrakePreset: String {
        (profile == .airy ? "Fast" : "Very Fast") + (format == .webm ? " 2160p60 4K AV1" : " 1080p30")
    }
    public var codecLabel: String { format == .webm ? "AV1" : "H.264" }
    public func validate() throws {
        if let fps, !fps.isFinite || fps < 1 || fps > 120 { throw AiruError("invalidFPS", "FPS must be between 1 and 120, or Original") }
    }
}
public struct VideoInfo: Codable, Sendable {
    public let sourceURL: URL
    public let width: Int
    public let height: Int
    public let duration: Double
    public let fps: Double
    public let audioTracks: Int
    public let fileSize: Int64
    public let contentSHA256: String
    public static let extensions: Set<String> = ["mp4", "mov", "m4v", "mkv", "webm", "avi", "mts", "m2ts"]
    public static func analyze(_ url: URL, handBrake: URL? = nil) async throws -> Self {
        do { return try await analyzeNative(url) }
        catch {
            try Task.checkCancellation()
            guard let handBrake, ["mkv", "webm"].contains(url.pathExtension.lowercased()) else { throw error }
            return try await scan(url, executable: handBrake)
        }
    }
    private static func scan(_ url: URL, executable: URL) async throws -> Self {
        let output = try await ProcessRunner().run(executable: executable,
            arguments: ["-i", url.path, "--scan", "--json", "--min-duration", "0"], timeout: 120)
        let text = output.stdout.contains("JSON Title Set:") ? output.stdout : output.stderr
        guard let marker = text.range(of: "JSON Title Set:"),
              let end = text[marker.upperBound...].lastIndex(of: "}") else { throw AiruError("invalidVideo", "HandBrake returned no video metadata") }
        let data = Data(text[marker.upperBound...end].utf8)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let titles = object["TitleList"] as? [[String: Any]], let title = titles.first,
              let geometry = title["Geometry"] as? [String: Any], let width = geometry["Width"] as? Int,
              let height = geometry["Height"] as? Int, let rate = title["FrameRate"] as? [String: Double],
              let numerator = rate["Num"], let denominator = rate["Den"], denominator > 0,
              let durationInfo = title["Duration"] as? [String: Double], let ticks = durationInfo["Ticks"],
              width > 0, height > 0, ticks > 0, numerator > 0 else {
            throw AiruError("invalidVideo", "Invalid HandBrake video metadata")
        }
        return Self(sourceURL: url, width: width, height: height, duration: ticks / 90000,
                    fps: numerator / denominator, audioTracks: (title["AudioList"] as? [Any])?.count ?? 0,
                    fileSize: try Files.size(url), contentSHA256: try Files.digest(url))
    }
    private static func analyzeNative(_ url: URL) async throws -> Self {
        try Task.checkCancellation()
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw AiruError("invalidVideo", "No readable video track") }
        let size = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let displayed = size.applying(transform)
        let duration = try await asset.load(.duration).seconds
        let fps = Double(try await track.load(.nominalFrameRate))
        guard duration.isFinite, duration > 0, fps.isFinite, fps > 0 else { throw AiruError("invalidVideo", "Invalid video duration or frame rate") }
        let formats = try await track.load(.formatDescriptions)
        // H.264/HEVC output is opaque; never silently discard alpha.
        for format in formats {
            let extensions = (CMFormatDescriptionGetExtensions(format) as NSDictionary?) ?? NSDictionary()
            if (extensions[kCMFormatDescriptionExtension_ContainsAlphaChannel] as? Bool) == true {
                throw AiruError("videoAlphaUnsupported", "Video with transparency is not supported by these compression profiles")
            }
        }
        return Self(sourceURL: url, width: Int(abs(displayed.width).rounded()), height: Int(abs(displayed.height).rounded()),
                    duration: duration, fps: fps, audioTracks: try await asset.loadTracks(withMediaType: .audio).count,
                    fileSize: try Files.size(url), contentSHA256: try Files.digest(url))
    }
}
public struct VideoResult: Codable, Sendable {
    public let cacheKey: String
    public let source: VideoInfo
    public let options: VideoOptions
    public let cachedFileURL: URL
    public let outputSize: Int64
    public let outputSHA256: String
    public let originalContainer: String?
    public let qualityRF: Double?
    public var keptOriginal: Bool { originalContainer != nil }
    public var fileExtension: String { originalContainer ?? options.format.rawValue }
    public var codecLabel: String { keptOriginal ? fileExtension.uppercased() : options.codecLabel }
    public var savingsPercentage: Double { 100 * (1 - Double(outputSize) / Double(max(1, source.fileSize))) }
}
private actor VideoProgress {
    var pending = ""
    var last: Double = 0
    let offset: Double
    let span: Double
    init(offset: Double, span: Double) { self.offset = offset; self.span = span }
    func consume(_ text: String, handler: ProgressHandler?) async {
        pending += text
        let expression = try! NSRegularExpression(pattern: #""Progress"\s*:\s*([0-9.]+)"#)
        let matches = expression.matches(in: pending, range: NSRange(pending.startIndex..., in: pending))
        for match in matches {
            if let range = Range(match.range(at: 1), in: pending), let value = Double(pending[range]), value.isFinite, value >= last, value <= 1 {
                last = value
                await handler?(ProgressUpdate(.optimizing, min(0.99, offset + value * span), "HandBrake encoding video"))
            }
        }
        pending = String(pending.suffix(256))
    }
}
/// Independent offline video engine. RF is an encoder setting, not a fabricated perceptual score.
public struct VideoCompressionEngine: Sendable {
    public let directory: URL
    public let cache: URL
    public init(directory: URL, cache: URL) { self.directory = directory; self.cache = cache.appendingPathComponent("video-v1") }
    public func prepare(_ source: URL, options: VideoOptions, progress: ProgressHandler? = nil) async throws -> VideoResult {
        try options.validate()
        let executable = directory.appendingPathComponent("bin/HandBrakeCLI")
        let info = try await VideoInfo.analyze(source, handBrake: executable)
        guard Files.fm.isExecutableFile(atPath: executable.path) else { throw AiruError("missingHandBrake", "Bundled HandBrakeCLI is missing. Run Scripts/bundle-handbrake.py and rebuild Airu") }
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let key = Files.hash(try encoder.encode(options) + Data((info.contentSHA256 + source.standardizedFileURL.path + (try Files.digest(executable)) + "video-v4-containers-fast").utf8))
        if let result = try? await require(key) { return result }
        // Quarantine invalid cache data without touching any original/export.
        Files.remove(cache.appendingPathComponent(key))
        try Files.directory(cache)
        let work = cache.appendingPathComponent(".staging-\(UUID())")
        try Files.directory(work); defer { Files.remove(work) }
        let file = work.appendingPathComponent("output.\(options.format.rawValue)")
        var args = ["-i", source.path, "-o", file.path, "--json", "--min-duration", "0", "-f", options.format.handBrakeFormat,
                    "-e", options.format == .webm ? "svt_av1_10bit" : "x264", "-q", String(options.rfCandidates[0]),
                    "--encoder-preset", options.format == .webm ? (options.profile == .airy ? "6" : "7") : (options.profile == .airy ? "fast" : "veryfast"), "--encopts", options.format == .webm ? "lp=2" : "threads=2", "--crop-mode", "none", "--non-anamorphic", "--width", String(info.width),
                    "--height", String(info.height), "-X", String(info.width), "-Y", String(info.height), "--no-comb-detect", "--no-decomb", "--all-audio", "-E", options.format == .webm ? "opus" : "ca_aac",
                    "--audio-fallback", options.format == .webm ? "opus" : "ca_aac", "--all-subtitles", "--markers"]
        args = ["--preset", options.handBrakePreset] + args + ["--encoder-level", "auto", "--ab", "160", "--mixdown", "stereo"]
        if options.format == .mp4 { args += ["--optimize"] }
        if let fps = options.fps { args += ["--rate", String(fps), "--cfr"] } else { args += ["--vfr"] }
        var accepted: VideoInfo?
        var acceptedRF: Double?
        for (index, rf) in options.rfCandidates.enumerated() {
            try Task.checkCancellation()
            Files.remove(file)
            args[args.firstIndex(of: "-q")! + 1] = String(rf)
            let offset = Double(index) / Double(options.rfCandidates.count)
            let observer = VideoProgress(offset: offset, span: 1 / Double(options.rfCandidates.count))
            await progress?(ProgressUpdate(.optimizing, offset, "HandBrake encoding video · RF \(rf)"))
            _ = try await ProcessRunner().run(executable: executable, arguments: args, timeout: 86400) {
                await observer.consume($0, handler: progress)
            }
            let output = try await VideoInfo.analyze(file, handBrake: executable)
            guard output.width == info.width, output.height == info.height,
                  abs(output.duration - info.duration) <= max(0.5, 2 / info.fps), output.audioTracks == info.audioTracks,
                  options.fps.map({ abs(output.fps - $0) < 0.1 }) ?? true else {
                throw AiruError("videoValidationFailed", "HandBrake output dimensions, duration, audio tracks or FPS did not match the requested video")
            }
            if output.fileSize < info.fileSize { accepted = output; acceptedRF = rf; break }
        }
        guard try Files.digest(source) == info.contentSHA256 else { throw AiruError("sourceChanged", "Video changed during compression") }
        var originalContainer: String?
        let storedFile: URL
        if accepted == nil {
            // An explicit FPS request must never be silently replaced by an unchanged source.
            guard options.fps == nil else { throw AiruError("noSmallerVideo", "No smaller video was produced with the requested FPS and container. Choose different settings or keep the original file.") }
            let ext = source.pathExtension.lowercased()
            guard ext == options.format.rawValue else { throw AiruError("noSmallerVideo", "No smaller video was produced; keep the original file") }
            originalContainer = ext
            Files.remove(file)
            storedFile = work.appendingPathComponent("output.\(ext)")
            try Files.fm.copyItem(at: source, to: storedFile)
        } else { storedFile = file }
        let final = cache.appendingPathComponent(key)
        let result = VideoResult(cacheKey: key, source: info, options: options, cachedFileURL: final.appendingPathComponent(storedFile.lastPathComponent),
                                 outputSize: try Files.size(storedFile), outputSHA256: try Files.digest(storedFile),
                                 originalContainer: originalContainer, qualityRF: acceptedRF)
        try encoder.encode(result).write(to: work.appendingPathComponent("result.json"), options: .atomic)
        do { try Files.fm.moveItem(at: work, to: final) }
        catch { if let existing = try? await require(key) { return existing }; throw error }
        return result
    }
    public func require(_ key: String) async throws -> VideoResult {
        guard key.count == 64, key.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else { throw AiruError("invalidKey", "Invalid video cache key") }
        let folder = cache.appendingPathComponent(key)
        let result = try JSONDecoder().decode(VideoResult.self, from: Data(contentsOf: folder.appendingPathComponent("result.json")))
        guard (result.originalContainer == nil || VideoInfo.extensions.contains(result.fileExtension)),
              result.outputSize <= result.source.fileSize,
              !result.keptOriginal || (result.options.fps == nil && result.outputSHA256 == result.source.contentSHA256),
              result.cacheKey == key, result.cachedFileURL.standardizedFileURL == folder.appendingPathComponent("output.\(result.fileExtension)").standardizedFileURL,
              try Files.digest(result.cachedFileURL) == result.outputSHA256, try Files.size(result.cachedFileURL) == result.outputSize,
              try Files.digest(result.source.sourceURL) == result.source.contentSHA256 else { throw AiruError("cacheInvalid", "Video cache or original changed") }
        try result.options.validate()
        let info = try await VideoInfo.analyze(result.cachedFileURL, handBrake: directory.appendingPathComponent("bin/HandBrakeCLI"))
        guard info.width == result.source.width, info.height == result.source.height,
              abs(info.duration - result.source.duration) <= max(0.5, 2 / result.source.fps),
              info.audioTracks == result.source.audioTracks,
              result.options.fps.map({ abs(info.fps - $0) < 0.1 }) ?? true else {
            throw AiruError("cacheInvalid", "Cached video metadata does not match its result")
        }
        return result
    }
    public func export(_ key: String, to folder: URL) async throws -> URL {
        let result = try await require(key)
        do { try Files.directory(folder) } catch { throw AiruError("authorizationRequired", "Select a writable export folder") }
        for index in 1...10000 {
            try Task.checkCancellation()
            let stem = result.source.sourceURL.deletingPathExtension().lastPathComponent
            let name = String(stem.prefix(80)) + "-comp" + (index == 1 ? "" : "-\(index)") + "." + result.fileExtension
            let target = folder.appendingPathComponent(name)
            let fd = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH)
            if fd < 0 {
                if errno == EEXIST { continue }
                throw AiruError("authorizationRequired", "Cannot write video; select a writable folder")
            }
            let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            do {
                let input = try FileHandle(forReadingFrom: result.cachedFileURL); defer { try? input.close() }
                while let data = try input.read(upToCount: 1 << 20), !data.isEmpty { try Task.checkCancellation(); try output.write(contentsOf: data) }
                try output.synchronize(); try output.close()
                guard try Files.digest(target) == result.outputSHA256 else { throw AiruError("exportFailed", "Video export checksum mismatch") }
                guard try Files.digest(result.source.sourceURL) == result.source.contentSHA256 else { throw AiruError("sourceChanged", "Video changed during export") }
                return target
            } catch { try? output.close(); Files.remove(target); throw error }
        }
        throw AiruError("exportFailed", "Too many duplicate export names")
    }
}
