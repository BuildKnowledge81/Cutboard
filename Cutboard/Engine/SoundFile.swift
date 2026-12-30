import AVFoundation

/// Makes a cleaned copy of a file's sound on the same clock: noise removed, levels evened out.
enum SoundFile {
    private static let rate = 48_000.0

    /// Returns false, writing nothing, when the file has no sound.
    static func clean(_ source: URL, to target: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> Bool {
        let asset = AVURLAsset(url: source)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { return false }
        let length = max(try await track.load(.timeRange).end.seconds, 0.01)

        let profiler = SoundProfiler(rate: rate)
        try read(asset, track) { l, r, t in
            profiler.add(l, r)
            progress(t / length * 0.4)
        }
        let cleaner = SoundCleaner(profile: profiler.finish())
        // A temporary name, so a cancelled job never leaves a half file that looks finished.
        let draft = target.deletingLastPathComponent().appending(path: "\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: draft) }
        try write(to: draft) { append in
            try read(asset, track) { l, r, t in
                let done = cleaner.process(l, r)
                try append(done.left, done.right)
                progress(0.4 + t / length * 0.6)
            }
            let tail = cleaner.finish()
            try append(tail.left, tail.right)
        }
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: draft, to: target)
        return true
    }

    /// Makes a copy with the voice changed. Returns false, writing nothing, when the file has no sound.
    static func change(_ source: URL, _ voice: VoiceKind, to target: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> Bool {
        let asset = AVURLAsset(url: source)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { return false }
        let length = max(try await track.load(.timeRange).end.seconds, 0.01), changer = VoiceChanger(voice, rate: rate)
        let draft = target.deletingLastPathComponent().appending(path: "\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: draft) }
        try write(to: draft) { append in
            try read(asset, track) { l, r, t in
                let done = changer.process(l, r)
                try append(done.left, done.right)
                progress(t / length)
            }
        }
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: draft, to: target)
        return true
    }

    static func write(_ effect: SoundEffect, to url: URL) throws {
        let samples = effect.samples()
        try write(to: url) { try $0(samples, samples) }
    }

    /// The file is only complete once the writer is gone, hence the separate scope. Lossless, so
    /// there's no encoder delay to knock it out of sync with the picture.
    private static func write(to url: URL, _ body: (_ append: ([Float], [Float]) throws -> Void) throws -> Void) throws {
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: Int(kAudioFormatAppleLossless), AVSampleRateKey: rate,
            AVNumberOfChannelsKey: 2, AVEncoderBitDepthHintKey: 16,
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        try body { l, r in
            guard !l.isEmpty else { return }
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(l.count)),
                  let channels = buffer.floatChannelData else { throw EditorError.failed("Couldn't write the sound.") }
            buffer.frameLength = AVAudioFrameCount(l.count)
            for i in l.indices {
                channels[0][i] = l[i]
                channels[1][i] = r[i]
            }
            try file.write(from: buffer)
        }
    }

    private static func read(_ asset: AVAsset, _ track: AVAssetTrack, _ body: ([Float], [Float], Double) throws -> Void) throws {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: Int(kAudioFormatLinearPCM), AVSampleRateKey: rate, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? EditorError.failed("Couldn't read the sound.") }
        defer { reader.cancelReading() }
        var first = true
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            if first, time > 0 {
                // Sound that starts late stays late.
                let gap = [Float](repeating: 0, count: Int(time * rate))
                try body(gap, gap, 0)
            }
            first = false
            guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            var values = [Float](repeating: 0, count: CMBlockBufferGetDataLength(block) / MemoryLayout<Float>.size)
            let bytes = values.count * MemoryLayout<Float>.size
            guard bytes > 0 else { continue }
            values.withUnsafeMutableBytes { raw in
                _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes, destination: raw.baseAddress!)
            }
            var l = [Float](repeating: 0, count: values.count / 2), r = l
            for i in l.indices {
                l[i] = values[i * 2]
                r[i] = values[i * 2 + 1]
            }
            try body(l, r, time)
        }
        if reader.status == .failed { throw reader.error ?? EditorError.failed("Couldn't read the sound.") }
    }
}
