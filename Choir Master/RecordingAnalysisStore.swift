import AVFoundation
import CryptoKit
import Darwin
import Foundation

nonisolated struct RecordingAnalysisResult: Codable, Sendable {
    let version: String
    let sourceHash: String
    var sourceStamp: String? = nil
    let config: RecordingAnalysisConfig
    let rate: Int
    let channels: Int
    let frames: Int64
    let total: Int
    let valid: Int
    let segments: Int
    let points: [RecordingAnalysisPoint]

    var coverage: Double { total == 0 ? 0 : Double(valid) / Double(total) }
    var duration: Double { Double(frames) / Double(rate) }

    func matches(hash: String, config: RecordingAnalysisConfig, rate: Int, channels: Int, frames: Int64) -> Bool {
        guard version == RecordingPitchAnalysis.version, sourceHash == hash, self.config == config,
              self.rate == rate, self.channels == channels, self.frames == frames,
              total == config.count(frames: frames, rate: rate), valid >= 0, valid <= total,
              segments >= 0, segments <= total, points.count <= 1200,
              (total == 0) == points.isEmpty else { return false }
        var previousFrame: Int64 = -1
        for point in points {
            guard point.frame > previousFrame, point.frame >= 0, point.frame <= frames,
                  point.cents?.isFinite ?? true, point.evidence.isFinite, (0...1).contains(point.evidence),
                  point.segment >= -1, point.segment < max(1, segments) else { return false }
            previousFrame = point.frame
        }
        return true
    }
}

nonisolated struct RecordingAnalysisStore {
    let source: URL
    var excluded: [ClosedRange<Double>] = []
    var cache: URL {
        source.deletingLastPathComponent().appendingPathComponent("Analysis", isDirectory: true)
            .appendingPathComponent(source.deletingPathExtension().lastPathComponent + ".json")
    }

    func resolve(a4: Double, progress: (Double) -> Void) throws -> RecordingAnalysisResult {
        let config = RecordingAnalysisConfig(a4: a4)
        let initialStamp = fileStamp()
        let file = try AVAudioFile(forReading: source, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        let rate = Int(format.sampleRate.rounded())
        guard (8000...192000).contains(rate), (1...2).contains(format.channelCount),
              file.length > 0 else { throw CocoaError(.fileReadCorruptFile) }
        let exclusions = excluded.map { ":\($0.lowerBound)-\($0.upperBound)" }.joined()
        let stamp = initialStamp.map { $0 + exclusions }
        let cacheBytes = (try? cache.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let cached: RecordingAnalysisResult? = if cacheBytes > 0, cacheBytes <= 2_000_000,
            let data = try? Data(contentsOf: cache) {
            try? JSONDecoder().decode(RecordingAnalysisResult.self, from: data)
        } else { nil }
        if let result = cached, let stamp, result.sourceStamp == stamp, initialStamp == fileStamp(),
           result.matches(hash: result.sourceHash, config: config, rate: rate,
                          channels: Int(format.channelCount), frames: file.length) {
            try Task.checkCancellation()
            progress(1)
            return result
        }
        let hash = try fingerprint { progress($0 * 0.1) }
        let cacheKey = hash + exclusions
        try Task.checkCancellation()
        if let result = cached,
           result.matches(hash: cacheKey, config: config, rate: rate, channels: Int(format.channelCount), frames: file.length),
           initialStamp == fileStamp() {
            if result.sourceStamp != stamp {
                var refreshed = result
                refreshed.sourceStamp = stamp
                if let data = try? JSONEncoder().encode(refreshed) { try? data.write(to: cache, options: .atomic) }
            }
            progress(1)
            return result
        }
        let projection = RecordingAnalysisProjection(frames: file.length, rate: rate, config: config)
        let analyzer = try RecordingPitchAnalysis(rate: rate, config: config, excluded: excluded, emit: projection.add)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16384) else {
            throw CocoaError(.fileReadTooLarge)
        }
        while file.framePosition < file.length {
            try Task.checkCancellation()
            try file.read(into: buffer, frameCount: 16384)
            guard buffer.frameLength > 0, let channels = buffer.floatChannelData else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let count = Int(buffer.frameLength)
            let left = UnsafeBufferPointer(start: channels[0], count: count)
            let right = format.channelCount == 2 ? UnsafeBufferPointer(start: channels[1], count: count) : nil
            try analyzer.accept(left: left, right: right)
            progress(0.1 + 0.8 * Double(file.framePosition) / Double(file.length))
        }
        analyzer.finish()
        projection.flush()
        try Task.checkCancellation()
        // Guard publication against a changed source while decoding.
        let finalHash = try fingerprint { progress(0.9 + 0.09 * $0) }
        guard hash == finalHash, initialStamp == fileStamp() else { throw CocoaError(.fileReadCorruptFile) }
        let result = RecordingAnalysisResult(version: RecordingPitchAnalysis.version, sourceHash: cacheKey, sourceStamp: stamp,
            config: config, rate: rate, channels: Int(format.channelCount), frames: file.length,
            total: projection.total, valid: projection.valid, segments: projection.segments, points: projection.points)
        try FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(result)
        try Task.checkCancellation()
        try data.write(to: cache, options: .atomic)
        progress(1)
        return result
    }

    private func fileStamp() -> String? {
        var info = stat()
        let status = source.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.lstat($0, &info) } ?? -1
        }
        guard status == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        let modified = info.st_mtimespec
        let changed = info.st_ctimespec
        return "\(info.st_dev):\(info.st_ino):\(info.st_size):\(modified.tv_sec):\(modified.tv_nsec):\(changed.tv_sec):\(changed.tv_nsec)"
    }

    private func fingerprint(progress: (Double) -> Void) throws -> String {
        let handle = try FileHandle(forReadingFrom: source)
        defer { try? handle.close() }
        let length = try handle.seekToEnd()
        try handle.seek(toOffset: 0)
        var digest = SHA256()
        var count: UInt64 = 0
        while true {
            try Task.checkCancellation()
            guard let data = try handle.read(upToCount: 65536), !data.isEmpty else { break }
            digest.update(data: data)
            count += UInt64(data.count)
            progress(Double(count) / Double(max(1, length)))
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
