import AVFoundation
import SwiftUI
import XCTest
@testable import Cutboard

/// Runs the real pipeline in the simulator: makes videos, renders them and looks at the pixels.
@MainActor
final class AppTests: XCTestCase {
    private var made: [UUID] = []
    override func tearDown() async throws { for id in made { MediaStore.delete(id) } }

    private func newProject(_ colors: UIColor...) async throws -> Project {
        var p = Project(name: "Test")
        made.append(p.id)
        for color in colors {
            let image = UIGraphicsImageRenderer(size: CGSize(width: 320, height: 180), format: {
                let f = UIGraphicsImageRendererFormat(); f.scale = 1; return f
            }()).image { c in color.setFill(); c.fill(CGRect(x: 0, y: 0, width: 320, height: 180)) }
            var clip = try await MediaStore.stillClip(from: image, in: p.id)
            clip.trimEnd = 2
            p.clips.append(clip)
        }
        return p
    }

    private func export(_ p: Project) async throws -> URL {
        let exporter = Exporter()
        await exporter.export(p, quality: .hd, fps: 30, hevc: false)
        guard case .finished(let url) = exporter.state else {
            XCTFail("Export ended as \(exporter.state)"); throw EditorError.failed("export")
        }
        let keep = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).mp4")
        try FileManager.default.moveItem(at: url, to: keep)
        return keep
    }

    /// Color at a normalized point (top-left origin), channels 0...255.
    private func color(_ url: URL, _ t: Double, _ x: Double, _ y: Double) async throws -> (r: Int, g: Int, b: Int) {
        let image = try await Tracker.frame(url: url, at: t)
        // The context owns its memory; pointing it at a Swift array would be unsafe after this line.
        let c = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.draw(image, in: CGRect(x: -x * Double(image.width), y: -(1 - y) * Double(image.height),
                                 width: Double(image.width), height: Double(image.height)))
        let px = try XCTUnwrap(c.data).assumingMemoryBound(to: UInt8.self)
        return withExtendedLifetime(c) { (Int(px[0]), Int(px[1]), Int(px[2])) }
    }

    func testBlurTimingAndPlacementInExport() async throws {
        var p = try await newProject(.red)
        // Top-left corner, from 0.5 to 1.5 seconds.
        var blur = BlurRegion(start: 0.5, end: 1.5, keyframes: [BlurKeyframe(time: 0, rect: NRect(x: 0.05, y: 0.05, w: 0.3, h: 0.3))])
        blur.style = .solid
        blur.shape = .rectangle
        p.clips[0].blurs = [blur]
        let url = try await export(p)
        let before = try await color(url, 0.2, 0.2, 0.2), during = try await color(url, 1, 0.2, 0.2)
        let elsewhere = try await color(url, 1, 0.2, 0.8), after = try await color(url, 1.8, 0.2, 0.2)
        XCTAssertGreaterThan(before.r, 180); XCTAssertLessThan(during.r, 40)
        XCTAssertGreaterThan(elsewhere.r, 180); XCTAssertGreaterThan(after.r, 180)
        let facts = try await Compressor.facts(url)
        XCTAssertEqual(facts.duration, 2, accuracy: 0.1); XCTAssertEqual(facts.width, 1280); XCTAssertEqual(facts.height, 720)
    }

    func testEveryBlurStyleAndShapeRenders() async throws {
        var p = try await newProject(.red)
        for (i, style) in BlurStyle.allCases.enumerated() {
            for (j, shape) in BlurShape.allCases.enumerated() {
                var b = BlurRegion(start: 0, end: 60, keyframes: [BlurKeyframe(time: 0, rect:
                    NRect(x: 0.1 + 0.3 * Double(i), y: 0.1 + 0.45 * Double(j), w: 0.2, h: 0.3))])
                b.style = style; b.shape = shape
                p.clips[0].blurs.append(b)
            }
        }
        let url = try await export(p)
        for y in [0.25, 0.7] {
            let blurred = try await color(url, 1, 0.2, y), solid = try await color(url, 1, 0.8, y)
            XCTAssertGreaterThan(blurred.r, 180); XCTAssertLessThan(solid.r, 40)
        }
    }

    func testTransitionOverlayTextAndSpeed() async throws {
        var p = try await newProject(.red, .blue)
        p.clips[0].transition = .dissolve
        p.clips[1].speed = 2
        p.clips[1].curve = SpeedCurve(start: 0, end: 2, rates: CurvePreset.hero.rates)
        p.texts = [TextOverlay(start: 0, end: 1)]
        let green = UIGraphicsImageRenderer(size: CGSize(width: 100, height: 100)).image { c in
            UIColor.green.setFill(); c.fill(CGRect(x: 0, y: 0, width: 100, height: 100))
        }
        let sticker = try MediaStore.newURL(ext: "png", in: p.id)
        try green.pngData()!.write(to: sticker)
        var item = OverlayItem(fileName: sticker.lastPathComponent, isStill: true, sourceDuration: 0,
                               sourceWidth: 100, sourceHeight: 100, start: 0, length: 1)
        item.keyframes[0].pose = Pose(x: 0.8, y: 0.2, scale: 0.3)
        p.overlays = [item]
        let url = try await export(p)
        let first = try await color(url, 0.5, 0.2, 0.2), over = try await color(url, 0.5, 0.8, 0.2)
        let last = try await color(url, p.duration - 0.2, 0.5, 0.5)
        XCTAssertGreaterThan(first.r, 180); XCTAssertGreaterThan(over.g, 150); XCTAssertLessThan(over.r, 150)
        XCTAssertGreaterThan(last.b, 180); XCTAssertLessThan(last.r, 80)
        let facts = try await Compressor.facts(url)
        XCTAssertEqual(facts.duration, p.duration, accuracy: 0.1)
    }

    func testCropShowsOnlyThatPart() async throws {
        var p = try await newProject(.red)
        let half = UIGraphicsImageRenderer(size: CGSize(width: 320, height: 180)).image { c in
            UIColor.red.setFill(); c.fill(CGRect(x: 0, y: 0, width: 160, height: 180))
            UIColor.blue.setFill(); c.fill(CGRect(x: 160, y: 0, width: 160, height: 180))
        }
        p.clips = [try await MediaStore.stillClip(from: half, in: p.id)]
        p.clips[0].trimEnd = 1
        p.clips[0].crop = NRect(x: 0.55, y: 0, w: 0.45, h: 1) // only blue
        let url = try await export(p)
        for x in [0.05, 0.5, 0.95] {
            let c = try await color(url, 0.5, x, 0.5)
            XCTAssertGreaterThan(c.b, 180); XCTAssertLessThan(c.r, 80)
        }
        // Turned a quarter clockwise, the red left half ends up on top.
        p.clips[0].crop = .full
        p.clips[0].quarterTurns = 1
        let turned = try await export(p)
        let top = try await color(turned, 0.5, 0.5, 0.2), bottom = try await color(turned, 0.5, 0.5, 0.8)
        XCTAssertGreaterThan(top.r, 180); XCTAssertGreaterThan(bottom.b, 180)
    }

    func testTimelineScrollsWithTheVideo() async throws {
        let p = try await newProject(.red, .blue, .green)
        let model = EditorModel(project: p)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: TimelineStrip(model: model).frame(height: 160))
        window.makeKeyAndVisible()
        try await Task.sleep(nanoseconds: 1_500_000_000)
        func find(_ v: UIView) -> TimelineScrollView? { (v as? TimelineScrollView) ?? v.subviews.lazy.compactMap(find).first }
        let scroller = try XCTUnwrap(find(window))
        XCTAssertEqual(scroller.contentSize.width, 360, accuracy: 1) // 6 seconds at 60 points
        XCTAssertLessThan(scroller.contentSize.height, 160) // fits, so it can't be dragged up or down
        for t in [0.0, 2.5, 6] {
            model.seek(to: t)
            XCTAssertEqual(scroller.contentOffset.x + scroller.bounds.width / 2, t * 60, accuracy: 0.5)
        }
        model.moveClip(p.clips[0].id, to: 2)
        XCTAssertEqual(model.project.clips.map(\.id), [p.clips[1].id, p.clips[2].id, p.clips[0].id])
        window.isHidden = true
        model.close()
    }

    // MARK: Smart tools

    /// Writes stereo sound made by `wave` (time -> sample).
    private func sound(_ seconds: Double, _ wave: (Double) -> Float) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).wav")
        let file = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: Int(kAudioFormatLinearPCM), AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16], commonFormat: .pcmFormatFloat32, interleaved: false)
        let n = Int(seconds * 48_000), buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(n))!
        buffer.frameLength = AVAudioFrameCount(n)
        for i in 0..<n { let v = wave(Double(i) / 48_000); buffer.floatChannelData![0][i] = v; buffer.floatChannelData![1][i] = v }
        try file.write(from: buffer)
        return url
    }

    func testCleanSoundKeepsTimeAndExportsAsSoundAndGIF() async throws {
        var p = try await newProject(.red, .blue)
        // Noise all along, a voice-like tone from 1 to 2 seconds.
        let raw = try sound(4) { t in Float.random(in: -0.01...0.01) + (t >= 1 && t < 2 ? Float(0.05 * sin(2 * .pi * 300 * t)) : 0) }
        let clean = MediaStore.url("x-clean.m4a", in: p.id)
        let made = try await SoundFile.clean(raw, to: clean) { _ in }
        XCTAssertTrue(made)
        let before = try await Listener.levels(raw, from: 0, to: 4, step: 0.1), after = try await Listener.levels(clean, from: 0, to: 4, step: 0.1)
        XCTAssertEqual(Double(after.count), 40, accuracy: 2)
        XCTAssertLessThan(after[30] / after[15], before[30] / before[15] / 2)
        XCTAssertGreaterThan(after[11], after[8] * 3); XCTAssertGreaterThan(after[18], after[21] * 3) // starts and stops on time
        let video = try await SoundFile.clean(MediaStore.url(p.clips[0].fileName, in: p.id), to: clean) { _ in }
        XCTAssertFalse(video)

        // Music turns down exactly while the voice is speaking.
        let music = try sound(4) { Float(0.3 * sin(2 * .pi * 2000 * $0)) }
        let voice = try await MediaStore.importAudio(from: try sound(4) { $0 >= 1.5 && $0 < 2.5 ? Float(0.02 * sin(2 * .pi * 200 * $0)) : 0 }, into: p.id)
        var song = try await MediaStore.importAudio(from: music, into: p.id)
        song.ducks = true; song.volume = 1
        var talk = voice; talk.title = "Voiceover"
        p.audio = [song, talk]
        let exporter = Exporter()
        await exporter.export(p, kind: .sound, quality: .hd, fps: 30, hevc: false)
        guard case .finished(let url) = exporter.state else { return XCTFail("\(exporter.state)") }
        XCTAssertEqual(url.pathExtension, "m4a")
        let mixed = try await Listener.levels(url, from: 0, to: 4, step: 0.1)
        XCTAssertLessThan(mixed[20], mixed[5] * 0.4); XCTAssertGreaterThan(mixed[35], mixed[5] * 0.8)

        await exporter.export(p, kind: .gif, quality: .hd, fps: 30, hevc: false)
        guard case .finished(let gif) = exporter.state else { return XCTFail("\(exporter.state)") }
        XCTAssertEqual(CGImageSourceGetCount(try XCTUnwrap(CGImageSourceCreateWithURL(gif as CFURL, nil))), 48)
    }

    func testZoomInExport() async throws {
        var p = try await newProject(.red)
        let picture = UIGraphicsImageRenderer(size: CGSize(width: 320, height: 180)).image { c in
            UIColor.red.setFill(); c.fill(CGRect(x: 0, y: 0, width: 320, height: 180))
            UIColor.blue.setFill(); c.fill(CGRect(x: 160, y: 90, width: 160, height: 90))
        }
        p.clips = [try await MediaStore.stillClip(from: picture, in: p.id)]
        p.clips[0].trimEnd = 4
        p.clips[0].zooms = [ZoomMoment(start: 1, end: 3, rect: NRect(x: 0.5, y: 0.5, w: 0.5, h: 0.5))]
        let url = try await export(p)
        for (t, blue) in [(0.5, false), (2.0, true), (3.5, false)] {
            let c = try await color(url, t, 0.1, 0.1)
            XCTAssertEqual(c.b > 150, blue, "at \(t)"); XCTAssertEqual(c.r > 150, !blue, "at \(t)")
        }
        let tags = try await AVURLAsset(url: url).load(.metadata)
        XCTAssertTrue(AVMetadataItem.metadataItems(from: tags, filteredByIdentifier: .quickTimeMetadataLocationISO6709).isEmpty)
    }

    func testSteadyingAShakyVideo() async throws {
        // A real video file whose picture jumps around: built by moving a patterned photo every frame.
        let p = try await newProject(.red)
        let photo = UIGraphicsImageRenderer(size: CGSize(width: 640, height: 360), format: { let f = UIGraphicsImageRendererFormat(); f.scale = 1; return f }()).image { c in
            UIColor.darkGray.setFill(); c.fill(CGRect(x: 0, y: 0, width: 640, height: 360))
            for i in 0..<40 { UIColor(hue: CGFloat(i) / 40, saturation: 0.7, brightness: 0.9, alpha: 1).setFill()
                c.fill(CGRect(x: (i * 137) % 600, y: (i * 89) % 330, width: 20 + i % 25, height: 15 + i % 20)) }
        }
        let url = try MediaStore.newURL(ext: "mov", in: p.id)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 640, AVVideoHeightKey: 360])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA), kCVPixelBufferWidthKey as String: 640, kCVPixelBufferHeightKey as String: 360])
        writer.add(input); writer.startWriting(); writer.startSession(atSourceTime: .zero)
        let base = CIImage(image: photo)!.clampedToExtent(), context = CIContext()
        var truth: [(x: Double, y: Double)] = []
        for n in 0..<45 {
            let x = (6 * sin(Double(n) * 1.9)).rounded(), y = (5 * cos(Double(n) * 2.6)).rounded() // y down
            truth.append((x / 640, y / 360))
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
            context.render(base.transformed(by: CGAffineTransform(translationX: x, y: -y)), to: buffer!, bounds: CGRect(x: 0, y: 0, width: 640, height: 360), colorSpace: nil)
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 2_000_000) }
            adaptor.append(buffer!, withPresentationTime: CMTime(value: CMTimeValue(n), timescale: 30))
        }
        input.markAsFinished(); await writer.finishWriting()
        let result = try await Steadier.analyze(url, from: 0, to: 1.5) { _ in }
        let steady = try XCTUnwrap(result)
        func travel(_ v: [Double]) -> Double { zip(v.dropFirst(), v).map { abs($0 - $1) }.reduce(0, +) }
        let xs = truth.indices.map { truth[$0].x + steady.offset(at: Double($0) / 30).x }, ys = truth.indices.map { truth[$0].y + steady.offset(at: Double($0) / 30).y }
        XCTAssertLessThan(travel(xs), travel(truth.map(\.x)) * 0.35); XCTAssertLessThan(travel(ys), travel(truth.map(\.y)) * 0.35)
    }

    func testFindsPlateAndMatchesColors() async throws {
        let p = try await newProject(.red)
        let sign = UIGraphicsImageRenderer(size: CGSize(width: 1280, height: 720)).image { c in
            UIColor.gray.setFill(); c.fill(CGRect(x: 0, y: 0, width: 1280, height: 720))
            UIColor.white.setFill(); c.fill(CGRect(x: 700, y: 450, width: 400, height: 110))
            ("KLM 4829" as NSString).draw(at: CGPoint(x: 730, y: 460), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 72), .foregroundColor: UIColor.black])
        }
        let clip = try await MediaStore.stillClip(from: sign, in: p.id)
        let found = try await Tracker.text(url: MediaStore.url(clip.fileName, in: p.id), at: 0)
        let plate = try XCTUnwrap(found.first { $0.isPlate }, "\(found.map(\.text))")
        XCTAssertEqual(plate.rect.midX, 0.68, accuracy: 0.08); XCTAssertEqual(plate.rect.midY, 0.7, accuracy: 0.06)

        func plain(_ color: UIColor) -> CGImage {
            UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64)).image { c in color.setFill(); c.fill(CGRect(x: 0, y: 0, width: 64, height: 64)) }.cgImage!
        }
        // Dark and blue should turn brighter and warmer to match a light orange one.
        let a = ColorMatcher.match(plain(UIColor(red: 0.3, green: 0.33, blue: 0.4, alpha: 1)), clip, to: plain(UIColor(red: 0.6, green: 0.55, blue: 0.48, alpha: 1)), clip)
        XCTAssertGreaterThan(a.exposure, 0.4); XCTAssertGreaterThan(a.warmth, 0.1)
    }

    /// Tall, uneven frame times and mono sound that starts late, like an iPhone screen recording.
    private func screenRecording(codec: AVVideoCodecType, width: Int = 1206, height: Int = 2622) async throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).mp4")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: codec, AVVideoWidthKey: width, AVVideoHeightKey: height])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA), kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height])
        writer.add(input); writer.startWriting(); writer.startSession(atSourceTime: .zero)
        let context = CIContext()
        var t = 0.0, n = 0
        while t < 3 {
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
            context.render(CIImage(color: CIColor(red: 1, green: 0, blue: 0)).cropped(to: CGRect(x: 0, y: 0, width: width, height: height)), to: buffer!)
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 2_000_000) }
            adaptor.append(buffer!, withPresentationTime: CMTime(seconds: t, preferredTimescale: 600))
            n += 1; t += n % 7 == 0 ? 0.35 : 1.0 / 60 // still screens skip frames
        }
        input.markAsFinished(); writer.endSession(atSourceTime: CMTime(value: 3, timescale: 1)); await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, "\(String(describing: writer.error))")
        return url
    }

    func testExportCheck() async throws {
        for codec in [AVVideoCodecType.h264, .hevc] {
            var p = Project(name: "Rec"); made.append(p.id)
            let raw = try await screenRecording(codec: codec), target = try MediaStore.newURL(ext: "mp4", in: p.id)
            try FileManager.default.moveItem(at: raw, to: target)
            p.clips = [try await MediaStore.clip(for: target)]
            for quality in [ExportQuality.fullHD, .ultraHD, .hd] { for hevc in [true, false] {
                let e = Exporter(), began = Date()
                let job = Task { await e.export(p, quality: quality, fps: 60, hevc: hevc) }
                let limit = Task { try await Task.sleep(nanoseconds: 90_000_000_000); print("CHECK stuck at \(e.progress)"); e.cancel() }
                await job.value; limit.cancel()
                print("CHECK source=\(codec.rawValue) \(quality.label) hevc=\(hevc) -> \(e.state) \(String(format: "%.1f", Date().timeIntervalSince(began)))s")
            } }
        }
    }

    func testBackupAndRestore() async throws {
        var p = try await newProject(.red, .blue)
        p.name = "Trip: day/1"
        try MediaStore.save(p)
        let originals = try p.clips.map { try Data(contentsOf: MediaStore.url($0.fileName, in: p.id)) }
        let file = try await MediaStore.backup(p) { _ in }
        MediaStore.delete(p.id)
        let back = try await MediaStore.restore(file)
        made.append(back.id)
        XCTAssertNotEqual(back.id, p.id); XCTAssertEqual(back.clips, p.clips); XCTAssertEqual(back.name, p.name)
        XCTAssertEqual(try back.clips.map { try Data(contentsOf: MediaStore.url($0.fileName, in: back.id)) }, originals)
        let source = try await color(MediaStore.url(back.clips[0].fileName, in: back.id), 0.5, 0.5, 0.5)
        let url = try await export(back), c = try await color(url, 0.5, 0.5, 0.5), again = try await color(url, 0.5, 0.5, 0.5)
        // Failed once with damaged video data in the simulator, so say which file was wrong.
        XCTAssertGreaterThan(c.r, 180, "export \(c), read again \(again), restored clip \(source)")
        try Data("nope".utf8).write(to: file)
        do { _ = try await MediaStore.restore(file); XCTFail("Should refuse") } catch {}
    }

    func testGreenScreenRemovesGreen() async throws {
        var p = try await newProject(.green)
        p.background = .white
        p.clips[0].cutout.mode = .greenScreen
        let c = try await color(try await export(p), 1, 0.5, 0.5)
        XCTAssertGreaterThan(c.r, 200); XCTAssertGreaterThan(c.b, 200)
    }

    func testReverse() async throws {
        let url = try await export(try await newProject(.red, .blue))
        let out = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).mov")
        try await Reverser.reverse(url: url, from: 0, to: 4, output: out) { _ in }
        let start = try await color(out, 0.5, 0.5, 0.5), end = try await color(out, 3.5, 0.5, 0.5)
        XCTAssertGreaterThan(start.b, 180); XCTAssertGreaterThan(end.r, 180)
        let clip = try await MediaStore.clip(for: out)
        XCTAssertEqual(clip.sourceDuration, 4, accuracy: 0.1)
    }

    func testCompress() async throws {
        let url = try await export(try await newProject(.red, .blue))
        let plan = try XCTUnwrap(CompressionPlan(VideoFacts(bytes: 5e6, duration: 4, width: 1280, height: 720, fps: 30, hasAudio: false),
                                                 level: .smallest))
        let out = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).mp4")
        try await Compressor.compress(url, plan: plan, to: out) { _ in }
        let facts = try await Compressor.facts(out)
        XCTAssertEqual(facts.duration, 4, accuracy: 0.15); XCTAssertEqual(Int(facts.width), plan.width)
        let c = try await color(out, 3.5, 0.5, 0.5)
        XCTAssertGreaterThan(c.b, 180)
    }

    /// Opens the real screens and saves pictures of them for a person to look at.
    func testScreens() async throws {
        var p = try await newProject(.systemOrange, .systemTeal)
        p.name = "City trip"
        p.texts = [TextOverlay(text: "Summer", start: 0, end: 3)]
        p.clips[0].blurs = [BlurRegion(start: 0, end: 2, keyframes: [BlurKeyframe(time: 0, rect: NRect(x: 0.35, y: 0.3, w: 0.3, h: 0.4))])]
        try MediaStore.save(p)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        func shoot(_ name: String, sideways: Bool = false, _ view: some View) async throws {
            let window = UIWindow(windowScene: scene)
            let controller = UIHostingController(rootView: view.preferredColorScheme(.dark).tint(.yellow))
            if sideways {
                window.frame = CGRect(x: 0, y: 0, width: 844, height: 390)
                controller.traitOverrides.verticalSizeClass = .compact
            }
            window.rootViewController = controller
            window.makeKeyAndVisible()
            try await Task.sleep(nanoseconds: 4_000_000_000)
            let f = UIGraphicsImageRendererFormat(); f.scale = 1
            let image = UIGraphicsImageRenderer(bounds: window.bounds, format: f).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            try image.jpegData(compressionQuality: 0.6)!.write(to: URL(fileURLWithPath: "/tmp/shot-\(name).jpg"))
            window.isHidden = true
        }
        try await shoot("home", ProjectsView())
        try await shoot("editor", NavigationStack { EditorView(project: p) })
        try await shoot("wide", sideways: true, NavigationStack { EditorView(project: p) })
        try await shoot("crop", CropView(clip: p.clips[0], source: MediaStore.url(p.clips[0].fileName, in: p.id), time: 0) { _, _, _ in })
        let model = EditorModel(project: p)
        try await Task.sleep(nanoseconds: 2_000_000_000)
        XCTAssertNil(model.notice); XCTAssertNotNil(model.player.currentItem)
        XCTAssertNotEqual(model.player.currentItem?.status, .failed)
        model.selection = .blur(clip: p.clips[0].id, blur: p.clips[0].blurs[0].id)
        try await shoot("blur", VStack(spacing: 0) {
            PreviewCanvas(model: model); TimelineStrip(model: model).frame(height: 160); BlurPanel(model: model).frame(height: 195)
        })
        model.selection = .clip(p.clips[0].id)
        try await shoot("clip", VStack(spacing: 0) { PreviewCanvas(model: model); TimelineStrip(model: model).frame(height: 160) })
        model.selection = .text(p.texts[0].id)
        try await shoot("text", TextPanel(model: model))
        model.selection = .clip(p.clips[1].id); model.seek(to: 2.2); model.addZoom()
        XCTAssertNotNil(model.selectedZoom)
        try await shoot("zoom", VStack(spacing: 0) {
            PreviewCanvas(model: model); TimelineStrip(model: model).frame(height: 160); ZoomPanel(model: model).frame(height: 195)
        })
        model.undo()
        let said = "So this is the plan. Um I mean we go left and then keep walking for a long while until the bridge. Then we stop.".split(separator: " ").enumerated().map {
            SpokenWord(text: String($1), start: Double($0) * 0.08, end: Double($0) * 0.08 + 0.06)
        }
        try await shoot("transcript", TranscriptSheet(model: model, words: [p.clips[0].id: said]))
        model.cutWords([p.clips[0].id: [5, 6, 7, 8]], of: [p.clips[0].id: said])
        XCTAssertEqual(model.project.clips.count, 3); XCTAssertLessThan(model.duration, 3.8); model.undo()
        try await shoot("found", FoundTextSheet(find: TextFind(clip: p.clips[0], time: 0, items: [
            FoundText(text: "KLM 4829", rect: .full), FoundText(text: "Main Street 12", rect: .full)])) { _ in })
        model.selection = .none
        model.seek(to: 0); model.addText()
        XCTAssertEqual(model.project.texts.last?.opacity(at: model.time), 1)
        model.undo(); model.selection = .none
        model.seek(to: 1); model.split(); XCTAssertEqual(model.project.clips.count, 3)
        model.undo(); XCTAssertEqual(model.project.clips.count, 2)
        model.close()
        try await shoot("compress", CompressView())
        try await shoot("export", ExportSheet(project: p))
    }
}
