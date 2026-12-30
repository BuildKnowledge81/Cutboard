import AVFoundation

/// Reads text aloud into a sound file, using the voices already on the phone.
final class Speaker: @unchecked Sendable {
    private let voice = AVSpeechSynthesizer()
    private let lock = NSLock()
    private var file: AVAudioFile?
    private var waiting: CheckedContinuation<Void, Error>?
    private var frames: AVAudioFramePosition = 0

    static func speak(_ text: String, to url: URL) async throws {
        let speaker = Speaker()
        try await speaker.write(text, to: url)
        withExtendedLifetime(speaker) {}
    }

    private func finish(_ error: Error?) {
        lock.lock()
        let done = waiting
        waiting = nil
        file = nil // closes it
        lock.unlock()
        if let error { done?.resume(throwing: error) } else { done?.resume() }
    }

    private func write(_ text: String, to url: URL) async throws {
        let utterance = AVSpeechUtterance(string: text)
        if let language = NSLinguisticTagger.dominantLanguage(for: text) { utterance.voice = AVSpeechSynthesisVoice(language: language) }
        let limit = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            if !Task.isCancelled { self?.finish(EditorError.failed("The voice didn't start. Try again in a moment.")) }
        }
        defer { limit.cancel() }
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            lock.withLock { waiting = done }
            voice.write(utterance) { [weak self] buffer in
                guard let self, let sound = buffer as? AVAudioPCMBuffer else { return }
                // An empty buffer means the end.
                if sound.frameLength == 0 {
                    self.finish(self.frames > 0 ? nil : EditorError.failed("There's nothing to read aloud."))
                    return
                }
                do {
                    try self.lock.withLock {
                        guard self.waiting != nil else { return }
                        if self.file == nil {
                            self.file = try AVAudioFile(forWriting: url, settings: sound.format.settings,
                                                        commonFormat: sound.format.commonFormat, interleaved: sound.format.isInterleaved)
                        }
                        try self.file?.write(from: sound)
                        self.frames += AVAudioFramePosition(sound.frameLength)
                    }
                } catch { self.finish(error) }
            }
        }
    }
}
