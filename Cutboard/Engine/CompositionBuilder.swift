import AVFoundation
import CoreImage
import ImageIO
import UIKit

extension Double {
    var cmTime: CMTime { CMTime(seconds: self, preferredTimescale: 600) }
}

struct BuiltTimeline {
    let composition: AVMutableComposition
    let videoComposition: AVMutableVideoComposition
    let audioMix: AVMutableAudioMix
}

/// Turns a `Project` into something AVFoundation can play or export.
/// Clips alternate between two video tracks so neighbours can overlap during a transition.
@MainActor
final class CompositionBuilder {
    private struct Source {
        let asset: AVURLAsset
        let video: AVAssetTrack?
        let audio: AVAssetTrack?
        let audioRange: CMTimeRange
        let orientation: CGImagePropertyOrientation
    }
    private var cache: [URL: Source] = [:]
    private var stills: [URL: CIImage] = [:]
    private var voices: [URL: [ClosedRange<Double>]] = [:]

    /// Overlay photos keep their transparency, so stickers and logos work.
    private func still(_ url: URL) -> CIImage? {
        if let hit = stills[url] { return hit }
        let image = CIImage(contentsOf: url, options: [.applyOrientationProperty: true])
        stills[url] = image
        return image
    }

    private func source(_ url: URL) async throws -> Source {
        if let hit = cache[url] { return hit }
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let video = try await asset.loadTracks(withMediaType: .video).first
        let audio = try await asset.loadTracks(withMediaType: .audio).first
        var orientation = CGImagePropertyOrientation.up
        if let video { orientation = CGImagePropertyOrientation(transform: try await video.load(.preferredTransform)) }
        var audioRange = CMTimeRange.zero
        if let audio { audioRange = try await audio.load(.timeRange) }
        let made = Source(asset: asset, video: video, audio: audio, audioRange: audioRange, orientation: orientation)
        cache[url] = made
        return made
    }

    /// When someone talks in a file, in its own time.
    private func voice(_ url: URL, _ source: Source) async -> [ClosedRange<Double>] {
        if let hit = voices[url] { return hit }
        guard source.audio != nil else { return [] }
        let levels = (try? await Listener.levels(url, from: 0, to: source.audioRange.end.seconds, step: 0.05)) ?? []
        let ranges = SpeechTools.talking(levels, step: 0.05)
        voices[url] = ranges
        return ranges
    }

    /// When someone talks on the timeline, in clips and in sounds that don't duck themselves.
    private func speech(_ project: Project, clips: [Source], audio: [Source]) async -> [ClosedRange<Double>] {
        var result: [ClosedRange<Double>] = []
        for (i, clip) in project.clips.enumerated() where clip.volume > 0 && !clip.isStill {
            for r in await voice(MediaStore.url(clip.soundFile, in: project.id), clips[i]) {
                let a = max(r.lowerBound, clip.trimStart), b = min(r.upperBound, clip.trimEnd), start = project.spans[i].start
                if b > a { result.append((start + clip.localTime(atSource: a))...(start + clip.localTime(atSource: b))) }
            }
        }
        for (i, item) in project.audio.enumerated() where item.isVoice && item.volume > 0 {
            for r in await voice(MediaStore.url(item.fileName, in: project.id), audio[i]) {
                let a = max(r.lowerBound, item.trimStart), b = min(r.upperBound, item.trimStart + item.length)
                if b > a { result.append((item.start + a - item.trimStart)...(item.start + b - item.trimStart)) }
            }
        }
        return result
    }

    func build(_ project: Project, shortSide: Double, fps: Int) async throws -> BuiltTimeline {
        var sources: [Source] = []
        for clip in project.clips { sources.append(try await source(MediaStore.url(clip.fileName, in: project.id))) }
        // Where each clip's sound comes from: its changed or cleaned copy, or the clip itself.
        var sounds = sources
        for (i, clip) in project.clips.enumerated() {
            if clip.soundFile != clip.fileName { sounds[i] = try await source(MediaStore.url(clip.soundFile, in: project.id)) }
        }
        var music: [Source] = []
        for item in project.audio { music.append(try await source(MediaStore.url(item.fileName, in: project.id))) }

        let composition = AVMutableComposition()
        var videoTracks: [AVMutableCompositionTrack] = []
        var audioTracks: [AVMutableCompositionTrack] = []
        for i in 0..<min(2, project.clips.count) {
            guard let v = composition.addMutableTrack(withMediaType: .video, preferredTrackID: CMPersistentTrackID(i + 1)),
                  let a = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: CMPersistentTrackID(i + 11))
            else { throw EditorError.failed("Couldn't build the timeline.") }
            videoTracks.append(v)
            audioTracks.append(a)
        }
        let clipMix = audioTracks.map { AVMutableAudioMixInputParameters(track: $0) }
        var mixes: [AVMutableAudioMixInputParameters] = clipMix

        let spans = project.spans
        for (i, clip) in project.clips.enumerated() {
            let span = spans[i], src = sources[i], heard = sounds[i], lane = i % 2
            guard let video = src.video else { throw EditorError.unreadable("a clip") }
            for piece in clip.pieces {
                let range = CMTimeRange(start: piece.sourceStart.cmTime, end: piece.sourceEnd.cmTime)
                let start = (span.start + piece.localStart).cmTime
                let length = (span.start + piece.localEnd).cmTime - start
                guard range.duration > .zero, length > .zero else { continue }
                try videoTracks[lane].insertTimeRange(range, of: video, at: start)
                videoTracks[lane].scaleTimeRange(CMTimeRange(start: start, duration: range.duration), toDuration: length)

                guard let audio = heard.audio else { continue }
                let usable = range.intersection(heard.audioRange)
                guard usable.duration > .zero else { continue }
                let ratio = length.seconds / range.duration.seconds
                let audioStart = (start.seconds + (usable.start - range.start).seconds * ratio).cmTime
                try audioTracks[lane].insertTimeRange(usable, of: audio, at: audioStart)
                audioTracks[lane].scaleTimeRange(CMTimeRange(start: audioStart, duration: usable.duration),
                                                 toDuration: (usable.duration.seconds * ratio).cmTime)
            }
            guard heard.audio != nil else { continue }
            Self.ramp(clipMix[lane], from: span.start, to: span.end, volume: clip.volume,
                      fadeIn: span.overlapIn, fadeOut: span.overlapOut)
        }

        let total = project.duration
        let dips = project.audio.contains { $0.ducks == true } ? await speech(project, clips: sounds, audio: music) : []
        for (i, item) in project.audio.enumerated() {
            guard let track = music[i].audio, item.start < total else { continue }
            let length = min(item.length, item.sourceDuration - item.trimStart, total - item.start)
            guard length > 0.05, let lane = composition.addMutableTrack(
                withMediaType: .audio, preferredTrackID: CMPersistentTrackID(i + 1001)) else { continue }
            try lane.insertTimeRange(CMTimeRange(start: item.trimStart.cmTime, duration: length.cmTime),
                                     of: track, at: item.start.cmTime)
            let mix = AVMutableAudioMixInputParameters(track: lane)
            let fadeIn = min(item.fadeIn, length / 2), fadeOut = min(item.fadeOut, length / 2)
            if item.ducks == true, !dips.isEmpty {
                let points = VolumeCurve.points(from: item.start, to: item.start + length, volume: item.volume,
                                                fadeIn: fadeIn, fadeOut: fadeOut, dips: dips)
                for (a, b) in zip(points, points.dropFirst()) {
                    mix.setVolumeRamp(fromStartVolume: Float(a.volume), toEndVolume: Float(b.volume),
                                      timeRange: CMTimeRange(start: a.time.cmTime, end: b.time.cmTime))
                }
            } else {
                Self.ramp(mix, from: item.start, to: item.start + length, volume: item.volume, fadeIn: fadeIn, fadeOut: fadeOut)
            }
            mixes.append(mix)
        }
        var overlays: [OverlayLayer] = []
        for (i, item) in project.overlays.enumerated() where item.start < total {
            let url = MediaStore.url(item.fileName, in: project.id)
            let fit = project.overlaySize(item, scale: 1), canvas = project.renderSize(shortSide: shortSide)
            let size = CGSize(width: fit.w * canvas.width, height: fit.h * canvas.height)
            if item.isStill {
                guard let picture = still(url) else { throw EditorError.unreadable("an overlay") }
                overlays.append(OverlayLayer(item: item, still: picture, trackID: kCMPersistentTrackID_Invalid,
                                             orientation: .up, size: size))
                continue
            }
            let src = try await source(url)
            let length = min(item.length, item.sourceDuration - item.trimStart, total - item.start)
            let id = CMPersistentTrackID(i + 2001)
            guard length > 0.05, let video = src.video,
                  let lane = composition.addMutableTrack(withMediaType: .video, preferredTrackID: id) else { continue }
            let range = CMTimeRange(start: item.trimStart.cmTime, duration: length.cmTime)
            try lane.insertTimeRange(range, of: video, at: item.start.cmTime)
            overlays.append(OverlayLayer(item: item, still: nil, trackID: id, orientation: src.orientation, size: size))

            let usable = range.intersection(src.audioRange)
            if let audio = src.audio, usable.duration > .zero, let sound = composition.addMutableTrack(
                withMediaType: .audio, preferredTrackID: CMPersistentTrackID(i + 3001)) {
                try sound.insertTimeRange(usable, of: audio, at: item.start.cmTime + (usable.start - range.start))
                let mix = AVMutableAudioMixInputParameters(track: sound)
                mix.setVolume(Float(item.volume), at: .zero)
                mixes.append(mix)
            }
        }
        // An audio lane that never received sound can make an export fail.
        for track in audioTracks where track.segments.isEmpty {
            composition.removeTrack(track)
            mixes.removeAll { $0.trackID == track.trackID }
        }

        let size = project.renderSize(shortSide: shortSide)
        let renderSize = CGSize(width: size.width, height: size.height)
        let videoComposition = AVMutableVideoComposition()
        videoComposition.customVideoCompositorClass = Compositor.self
        videoComposition.renderSize = renderSize
        videoComposition.frameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
        videoComposition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        videoComposition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        videoComposition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        videoComposition.instructions = instructions(project, spans: spans, sources: sources,
                                                     overlays: overlays, size: renderSize)

        let audioMix = AVMutableAudioMix()
        audioMix.inputParameters = mixes
        return BuiltTimeline(composition: composition, videoComposition: videoComposition, audioMix: audioMix)
    }

    private static func ramp(_ mix: AVMutableAudioMixInputParameters, from: Double, to: Double,
                             volume: Double, fadeIn: Double, fadeOut: Double) {
        let v = Float(volume)
        if fadeIn > 0.01 {
            mix.setVolumeRamp(fromStartVolume: 0, toEndVolume: v,
                              timeRange: CMTimeRange(start: from.cmTime, end: (from + fadeIn).cmTime))
        } else {
            mix.setVolume(v, at: from.cmTime)
        }
        if fadeOut > 0.01 {
            mix.setVolumeRamp(fromStartVolume: v, toEndVolume: 0,
                              timeRange: CMTimeRange(start: (to - fadeOut).cmTime, end: to.cmTime))
        }
    }

    private func instructions(_ project: Project, spans: [ClipSpan], sources: [Source],
                              overlays: [OverlayLayer], size: CGSize) -> [RenderInstruction] {
        let texts = project.texts.compactMap { TextLayer($0, canvas: size) }
        func layer(_ i: Int) -> ClipLayer {
            ClipLayer(trackID: CMPersistentTrackID(i % 2 + 1), clip: project.clips[i], start: spans[i].start,
                      orientation: sources[i].orientation, placement: project.placement(of: project.clips[i]),
                      table: project.clips[i].lutFile.flatMap { ColorTables.shared.entry(MediaStore.url($0, in: project.id)) })
        }
        var result: [RenderInstruction] = []
        func add(_ from: Double, _ to: Double, _ layers: [ClipLayer], _ transition: TransitionKind) {
            let range = CMTimeRange(start: from.cmTime, end: to.cmTime)
            guard range.duration > .zero else { return }
            result.append(RenderInstruction(timeRange: range, layers: layers, transition: transition,
                                            texts: texts,
                                            overlays: overlays.filter { $0.item.start < to && $0.item.end > from },
                                            background: project.background, frame: project.frame))
        }
        for i in spans.indices {
            let s = spans[i]
            add(s.start + s.overlapIn, s.end - s.overlapOut, [layer(i)], .none)
            if s.overlapOut > 0 {
                add(s.end - s.overlapOut, s.end, [layer(i), layer(i + 1)], project.clips[i].transition)
            }
        }
        return result
    }
}

extension CGImagePropertyOrientation {
    /// Orientation equivalent to a video track's preferredTransform.
    init(transform t: CGAffineTransform) {
        switch (t.a.rounded(), t.b.rounded(), t.c.rounded(), t.d.rounded()) {
        case (0, 1, -1, 0): self = .right
        case (0, -1, 1, 0): self = .left
        case (-1, 0, 0, -1): self = .down
        case (-1, 0, 0, 1): self = .upMirrored
        case (1, 0, 0, -1): self = .downMirrored
        case (0, 1, 1, 0): self = .leftMirrored
        case (0, -1, -1, 0): self = .rightMirrored
        default: self = .up
        }
    }
}
