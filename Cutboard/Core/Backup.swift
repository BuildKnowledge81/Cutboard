import Foundation

/// One file holding a whole project: a short list of contents followed by the files themselves.
enum Backup {
    struct Entry: Codable {
        var name: String
        var size: UInt64
        /// Missing in backups made by the first preview.
        var checksum: UInt64?
    }
    enum Problem: LocalizedError {
        case notABackup, damaged
        var errorDescription: String? {
            self == .notABackup ? "That file isn't a Cutboard backup." : "That backup is damaged or incomplete."
        }
    }
    static let fileExtension = "cutboard"
    private static let magic = Data("CUTBOARD1\n".utf8)
    private static let chunk = 1 << 20

    /// FNV-1a over eight bytes at a time: catches damage, and keeps up with large videos.
    private struct Checksum {
        private(set) var value: UInt64 = 0xcbf2_9ce4_8422_2325
        mutating func add(_ data: Data) {
            data.withUnsafeBytes { raw in
                var i = 0
                while i + 8 <= raw.count {
                    mix(UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: i, as: UInt64.self)))
                    i += 8
                }
                while i < raw.count {
                    mix(UInt64(raw[i]))
                    i += 1
                }
            }
        }
        private mutating func mix(_ v: UInt64) {
            value = (value ^ v) &* 0x100_0000_01b3
            value ^= value >> 32
        }
    }

    /// Hands over exactly `size` bytes, piece by piece, and returns their checksum.
    private static func pass(_ file: FileHandle, _ size: UInt64, _ body: (Data) throws -> Void) throws -> UInt64 {
        var left = size, sum = Checksum()
        while left > 0 {
            try Task.checkCancellation()
            guard let data = try file.read(upToCount: Int(min(left, UInt64(chunk)))), !data.isEmpty else { throw Problem.damaged }
            // Full pieces only, so the checksum doesn't depend on how reads were split.
            var piece = data
            let wanted = Int(min(left, UInt64(chunk)))
            while piece.count < wanted {
                guard let more = try file.read(upToCount: wanted - piece.count), !more.isEmpty else { throw Problem.damaged }
                piece.append(more)
            }
            sum.add(piece)
            try body(piece)
            left -= UInt64(piece.count)
        }
        return sum.value
    }

    static func write(project: Data, media: [URL], to target: URL, progress: (Double) -> Void = { _ in }) throws {
        var entries = [Entry(name: "project.json", size: UInt64(project.count))]
        for url in media {
            let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber
            let file = try FileHandle(forReadingFrom: url), length = size?.uint64Value ?? 0
            defer { try? file.close() }
            entries.append(Entry(name: url.lastPathComponent, size: length, checksum: try pass(file, length) { _ in }))
        }
        let list = try JSONEncoder().encode(entries), total = Double(max(entries.reduce(0) { $0 + $1.size }, 1))
        try Data().write(to: target)
        let out = try FileHandle(forWritingTo: target)
        defer { try? out.close() }
        try out.write(contentsOf: magic)
        try out.write(contentsOf: Data((0..<8).map { UInt8(truncatingIfNeeded: UInt64(list.count) >> (8 * UInt64($0))) }))
        try out.write(contentsOf: list)
        try out.write(contentsOf: project)
        var done = Double(project.count)
        for (url, entry) in zip(media, entries.dropFirst()) {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            let sum = try pass(file, entry.size) { data in
                try out.write(contentsOf: data)
                done += Double(data.count)
                progress(done / total)
            }
            guard sum == entry.checksum else { throw Problem.damaged }
        }
    }

    /// Unpacks the media into `folder` and returns the project file's contents.
    static func read(_ source: URL, mediaInto folder: URL, progress: (Double) -> Void = { _ in }) throws -> Data {
        let file = try FileHandle(forReadingFrom: source)
        defer { try? file.close() }
        guard try file.read(upToCount: magic.count) == magic else { throw Problem.notABackup }
        guard let head = try file.read(upToCount: 8), head.count == 8 else { throw Problem.damaged }
        let length = head.reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        guard length < 10_000_000, let list = try file.read(upToCount: Int(length)), list.count == Int(length),
              let entries = try? JSONDecoder().decode([Entry].self, from: list), entries.first?.name == "project.json",
              entries[0].size < 200_000_000,
              // Names come from a file, so never let one point outside the folder.
              entries.allSatisfy({ !$0.name.isEmpty && !$0.name.contains("/") && !$0.name.hasPrefix(".") })
        else { throw Problem.damaged }
        guard let project = try file.read(upToCount: Int(entries[0].size)), project.count == Int(entries[0].size) else { throw Problem.damaged }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (n, entry) in entries.dropFirst().enumerated() {
            let target = folder.appendingPathComponent(entry.name)
            try Data().write(to: target)
            let out = try FileHandle(forWritingTo: target)
            defer { try? out.close() }
            let sum = try pass(file, entry.size) { try out.write(contentsOf: $0) }
            guard entry.checksum == nil || entry.checksum == sum else { throw Problem.damaged }
            progress(Double(n + 1) / Double(entries.count))
        }
        return project
    }
}

extension Project {
    /// Every media file the project still uses.
    var mediaFiles: Set<String> {
        Set(clips.map(\.fileName) + clips.compactMap(\.cleanSound) + clips.compactMap(\.voiceSound)
            + clips.compactMap(\.lutFile) + audio.map(\.fileName)
            + audio.compactMap(\.originalFile) + overlays.map(\.fileName))
    }
}
