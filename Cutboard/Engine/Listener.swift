import AVFoundation
import Speech

/// Listens to a clip's sound: loudness for cutting silence, words for captions.
enum Listener {
    private static let sampleRate = 16_000.0
    private static let settings: [String: Any] = [
        AVFormatIDKey: Int(kAudioFormatLinearPCM),
        AVSampleRateKey: sampleRate,
        AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 32,
        AVLinearPCMIsFloatKey: true,
        AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: false,
    ]

    /// Calls `body` with each buffer of mono sound. Returns false when the file has no sound.
    private static func read(_ url: URL, from start: Double, to end: Double, _ body: (CMSampleBuffer) -> Void) async throws -> Bool {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { return false }
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: start.cmTime, end: end.cmTime)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? EditorError.failed("Couldn't read the sound.") }
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            body(sample)
        }
        if reader.status == .failed { throw reader.error ?? EditorError.failed("Couldn't read the sound.") }
        return true
    }

    /// Average loudness (0...1) every `step` seconds.
    static func levels(_ url: URL, from start: Double, to end: Double, step: Double) async throws -> [Double] {
        let window = Int(step * sampleRate)
        var result: [Double] = [], sum = 0.0, count = 0
        _ = try await read(url, from: start, to: end) { sample in
            guard let block = CMSampleBufferGetDataBuffer(sample) else { return }
            var values = [Float](repeating: 0, count: CMBlockBufferGetDataLength(block) / MemoryLayout<Float>.size)
            let bytes = values.count * MemoryLayout<Float>.size
            guard bytes > 0 else { return }
            values.withUnsafeMutableBytes { raw in
                _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes, destination: raw.baseAddress!)
            }
            for v in values {
                sum += Double(v * v)
                count += 1
                if count == window {
                    result.append((sum / Double(window)).squareRoot())
                    sum = 0
                    count = 0
                }
            }
        }
        return result
    }

    static func requestPermission() async -> Bool {
        await withCheckedContinuation { done in
            SFSpeechRecognizer.requestAuthorization { done.resume(returning: $0 == .authorized) }
        }
    }

    /// Languages this device can transcribe without sending sound anywhere.
    static func languages() -> [Locale] {
        SFSpeechRecognizer.supportedLocales()
            .filter { SFSpeechRecognizer(locale: $0)?.supportsOnDeviceRecognition == true }
            .sorted { name($0) < name($1) }
    }
    static func name(_ locale: Locale) -> String {
        Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier
    }

    /// Words with source times. Runs on the device only.
    static func words(_ url: URL, from start: Double, to end: Double, locale: Locale,
                      progress: @escaping @Sendable (Double) -> Void) async throws -> [SpokenWord] {
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.supportsOnDeviceRecognition else {
            throw EditorError.failed("This phone can't caption that language on its own. Add it under Settings > General > Keyboard > Dictation Languages.")
        }
        let step = 0.1
        let loudness = try await levels(url, from: start, to: end, step: step)
        guard (loudness.max() ?? 0) > 0.003 else { return [] }

        var words: [SpokenWord] = [], from = start
        while from < end - 0.2 {
            try Task.checkCancellation()
            // Recognition is limited to about a minute, so break at the quietest moment before that.
            var to = end
            if end - from > 50 {
                let a = min(Int((from - start + 35) / step), loudness.count), b = min(Int((from - start + 50) / step), loudness.count)
                let quiet = (a..<b).min { loudness[$0] < loudness[$1] } ?? b
                to = max(start + Double(quiet) * step, from + 10)
            }
            words += try await recognize(url, from: from, to: to, with: recognizer)
            from = to
            progress((from - start) / max(end - start, 0.01))
        }
        return words
    }

    private static func recognize(_ url: URL, from start: Double, to end: Double, with recognizer: SFSpeechRecognizer) async throws -> [SpokenWord] {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        guard try await read(url, from: start, to: end, { request.appendAudioSampleBuffer($0) }) else { return [] }
        request.endAudio()

        return try await withCheckedThrowingContinuation { done in
            var answered = false
            recognizer.recognitionTask(with: request) { result, error in
                guard !answered else { return }
                if let result, result.isFinal {
                    answered = true
                    done.resume(returning: result.bestTranscription.segments.map {
                        SpokenWord(text: $0.substring, start: start + $0.timestamp, end: start + $0.timestamp + $0.duration)
                    })
                } else if let error {
                    answered = true
                    // "No speech detected" is an ordinary answer for a quiet stretch.
                    if (error as NSError).code == 1110 { done.resume(returning: []) } else { done.resume(throwing: error) }
                }
            }
        }
    }
}
