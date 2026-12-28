import Foundation

enum CompressionLevel: String, CaseIterable, Sendable {
    case better, balanced, smallest
    var label: String {
        switch self {
        case .better: return "Better quality"
        case .balanced: return "Balanced"
        case .smallest: return "Smallest"
        }
    }
    /// Share of the original size to aim for.
    var ratio: Double {
        switch self {
        case .better: return 0.6
        case .balanced: return 0.35
        case .smallest: return 0.15
        }
    }
}

struct VideoFacts: Hashable, Sendable {
    var bytes: Double
    var duration: Double
    /// Size as stored in the file, before any rotation.
    var width: Double
    var height: Double
    var fps: Double
    var hasAudio: Bool
}

/// What to encode so the result lands near the wanted size.
struct CompressionPlan: Hashable, Sendable {
    var width: Int
    var height: Int
    var videoBitrate: Double
    var audioBitrate: Double
    var estimatedBytes: Double

    /// Nil when the video can't be made meaningfully smaller this way.
    /// `limit` is a file size to stay under, and replaces the level when given.
    init?(_ v: VideoFacts, level: CompressionLevel, limit: Double? = nil) {
        guard v.duration > 0, v.bytes > 0, v.width > 0, v.height > 0 else { return nil }
        // Aim a little under a hard limit, since encoders overshoot.
        let wanted = limit.map { $0 * 0.9 } ?? v.bytes * level.ratio
        let total = min(wanted, v.bytes * 0.9) * 8 / v.duration
        audioBitrate = !v.hasAudio ? 0 : total > 1_000_000 ? 128_000 : 64_000
        videoBitrate = total - audioBitrate
        guard videoBitrate >= 100_000 else { return nil }

        // Fewer, cleaner pixels look better than many starved ones.
        let short = min(v.width, v.height), long = max(v.width, v.height), fps = max(v.fps, 1)
        var chosen = min(short, 360)
        for size in [short, 2160, 1440, 1080, 720, 540] where size <= short {
            let pixels = size * size * long / short
            if videoBitrate / (pixels * fps) >= 0.035 { chosen = size; break }
        }
        func even(_ x: Double) -> Int { max(2, Int((x / 2).rounded()) * 2) }
        width = even(v.width * chosen / short)
        height = even(v.height * chosen / short)
        estimatedBytes = total * v.duration / 8
    }
}
