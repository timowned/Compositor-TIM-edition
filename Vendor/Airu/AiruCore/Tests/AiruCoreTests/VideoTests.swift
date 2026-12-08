import Foundation
import Testing
import AVFoundation
@testable import AiruCore

@MainActor @Suite(.serialized) struct VideoTests {
    private func fixture(_ url: URL, compact: Bool = false) async throws {
let width = compact ? 64 : 320, height = compact ? 64 : 180
try? FileManager.default.removeItem(at: url)
let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height, AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 3000000]])
let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB, kCVPixelBufferWidthKey as String:width,kCVPixelBufferHeightKey as String:height])
writer.add(input); writer.startWriting(); writer.startSession(atSourceTime: .zero)
for frame in 0..<60 {
 while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
 var buffer: CVPixelBuffer?; CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
 let pixel = buffer!; CVPixelBufferLockBaseAddress(pixel, []); let bytes=CVPixelBufferGetBaseAddress(pixel)!.assumingMemoryBound(to: UInt8.self)
 for y in 0..<height { for x in 0..<width { let i=y*CVPixelBufferGetBytesPerRow(pixel)+x*4; bytes[i]=255;bytes[i+1]=compact ? 0 : UInt8((x+frame*3)%256); bytes[i+2]=compact ? 0 : UInt8(y%256); bytes[i+3]=compact ? 0 : UInt8((x+y+frame)%256) } }
 CVPixelBufferUnlockBaseAddress(pixel, []); adaptor.append(pixel, withPresentationTime: CMTime(value:Int64(frame),timescale:30))
}
input.markAsFinished()
        await writer.finishWriting()
        if let error = writer.error { throw error }
        if compact { return }
        // A real PCM audio track verifies HandBrake's passthrough/fallback path.
        let audioURL = url.deletingPathExtension().appendingPathExtension("wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 96000)!
        buffer.frameLength = 96000
        for channel in 0..<2 { for i in 0..<96000 {
            buffer.floatChannelData![channel][i] = Float(sin(Double(i) * 2 * .pi * 440 / 48000) * 0.1)
        } }
        do {
            let audio = try AVAudioFile(forWriting: audioURL, settings: format.settings)
            try audio.write(from: buffer)
        }
        let composition = AVMutableComposition()
        let videoAsset = AVURLAsset(url: url), audioAsset = AVURLAsset(url: audioURL)
        let videoTrack = try await videoAsset.loadTracks(withMediaType: .video).first!
        let audioTrack = try await audioAsset.loadTracks(withMediaType: .audio).first!
        let range = CMTimeRange(start: .zero, duration: CMTime(seconds: 2, preferredTimescale: 600))
        try composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!.insertTimeRange(range, of: videoTrack, at: .zero)
        try composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!.insertTimeRange(range, of: audioTrack, at: .zero)
        let withAudio = url.deletingLastPathComponent().appendingPathComponent("audio-video.mov")
        let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough)!
        exporter.outputURL = withAudio; exporter.outputFileType = .mov
        await exporter.export()
        if let error = exporter.error { throw error }
        try FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: withAudio, to: url)
    }
    private var project: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }; return url
    }
    @Test func profilesFPSCacheAndSafeExport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("video.mov")
        try await fixture(source)
        let original = try await VideoInfo.analyze(source)
        #expect(original.audioTracks == 1)
        let engine = VideoCompressionEngine(directory: project.appendingPathComponent("Resources/HandBrake"), cache: root)
        var keys: [String] = []
        for options in [VideoOptions(), VideoOptions(profile: .superlight), VideoOptions(fps: 24)] {
            let result = try await engine.prepare(source, options: options)
            let decoded = try await VideoInfo.analyze(result.cachedFileURL)
            #expect(decoded.width == 320 && decoded.height == 180)
            #expect(decoded.audioTracks == 1)
            #expect(abs(decoded.fps - (options.fps ?? 30)) < 0.1)
            #expect(abs(decoded.duration - 2) < 0.1)
            #expect(result.outputSize == decoded.fileSize && result.outputSize > 0)
            if options.profile == .superlight { #expect(result.qualityRF == 24 && result.codecLabel == "H.264") }
            #expect(result.outputSize < original.fileSize)
            #expect(try await engine.prepare(source, options: options).cacheKey == result.cacheKey)
            let first = try await engine.export(result.cacheKey, to: root.appendingPathComponent("out"))
            let second = try await engine.export(result.cacheKey, to: root.appendingPathComponent("out"))
            #expect(first != second && first != source)
            #expect(try Files.digest(first) == result.outputSHA256)
            keys.append(result.cacheKey)
        }
        #expect(Set(keys).count == 3)
        #expect(try Files.digest(source) == original.contentSHA256)
        try Data("corrupt".utf8).write(to: source)
        await #expect(throws: (any Error).self) { try await engine.require(keys[0]) }
    }
    @Test func compactVideoNeverGrowsAndFPSIsNeverSilentlyDiscarded() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("compact.mov")
        try await fixture(source, compact: true)
        let engine = VideoCompressionEngine(directory: project.appendingPathComponent("Resources/HandBrake"), cache: root)
        let first = try await engine.prepare(source, options: .init(profile: .superlight))
        #expect(first.outputSize <= first.source.fileSize)
        // A second pass over the already compact flat-video encode exercises
        // the no-improvement path with the actual Very Fast encoder.
        let reference = first.keptOriginal ? source : first.cachedFileURL
        let result = try await engine.prepare(reference, options: .init(profile: .superlight))
        #expect(result.outputSize <= result.source.fileSize)
        #expect(result.keptOriginal)
        #expect(result.qualityRF == nil && result.fileExtension == reference.pathExtension)
        #expect(try Files.digest(result.cachedFileURL) == Files.digest(reference))
        let exported = try await engine.export(result.cacheKey, to: root.appendingPathComponent("out"))
        #expect(exported.pathExtension == reference.pathExtension)
        #expect(try Files.digest(exported) == Files.digest(reference))
        do {
            let changed = try await engine.prepare(reference, options: .init(profile: .superlight, fps: 24))
            #expect(!changed.keptOriginal && changed.outputSize < changed.source.fileSize)
            #expect(abs(try await VideoInfo.analyze(changed.cachedFileURL).fps - 24) < 0.1)
        } catch {
            #expect(AiruError.wrapping(error).code == "noSmallerVideo")
        }
    }
    @Test func realContainersProfilesAndCacheKeys() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("containers.mov")
        try await fixture(source)
        let directory = project.appendingPathComponent("Resources/HandBrake")
        let engine = VideoCompressionEngine(directory: directory, cache: root)
        let helper = directory.appendingPathComponent("bin/HandBrakeCLI")
        var keys = Set<String>()
        for format in VideoContainer.allCases {
            for profile in VideoProfile.allCases {
                let options = VideoOptions(profile: profile, fps: 24, container: format)
                let result = try await engine.prepare(source, options: options)
                #expect(!result.keptOriginal && result.outputSize < result.source.fileSize)
                #expect(result.fileExtension == format.rawValue)
                #expect(result.qualityRF == (format == .webm ? (profile == .airy ? 34.5 : 43) : (profile == .airy ? 22 : 24)))
                let info = try await VideoInfo.analyze(result.cachedFileURL, handBrake: helper)
                #expect(info.width == 320 && info.height == 180 && info.audioTracks == 1)
                #expect(abs(info.fps - 24) < 0.1)
                #expect(try await engine.require(result.cacheKey).outputSHA256 == result.outputSHA256)
                let exported = try await engine.export(result.cacheKey, to: root.appendingPathComponent("out"))
                #expect(exported.pathExtension == format.rawValue)
                #expect(try Files.digest(exported) == result.outputSHA256)
                let bytes = try Data(contentsOf: exported)
                if format == .mp4 { #expect(bytes.prefix(32).range(of: Data("ftyp".utf8)) != nil) }
                else { #expect(bytes.prefix(4) == Data([0x1a, 0x45, 0xdf, 0xa3])) }
                keys.insert(result.cacheKey)
            }
        }
        #expect(keys.count == 6)
    }
    @Test func invalidFPSAndCancelledWork() async throws {
        for fps in [0.0, -1, 121, Double.nan, .infinity] {
            #expect(throws: AiruError.self) { try VideoOptions(fps: fps).validate() }
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let engine = VideoCompressionEngine(directory: project.appendingPathComponent("Resources/HandBrake"), cache: root)
        let task = Task { try await engine.prepare(URL(fileURLWithPath: "/nonexistent"), options: .init()) }
        task.cancel()
        await #expect(throws: (any Error).self) { try await task.value }
    }
}
