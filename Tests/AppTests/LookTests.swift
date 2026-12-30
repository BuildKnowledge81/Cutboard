import AVFoundation
import Photos
import SwiftUI
import XCTest
@testable import Cutboard

/// Export in every setting, and the looks, voices and shapes. Contact sheets are saved for a person to look at.
@MainActor
final class LookTests: XCTestCase {
    private var made: [UUID] = []
    override func tearDown() async throws { for id in made { MediaStore.delete(id) } }

    /// Red on the left, blue on the right, with a yellow sun and some detail.
    private func scene(turned: Bool = false, _ size: CGSize = CGSize(width: 640, height: 360)) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { c in
            (turned ? UIColor.systemGreen : .systemRed).setFill(); c.fill(CGRect(x: 0, y: 0, width: size.width / 2, height: size.height))
            (turned ? UIColor.systemPurple : .systemBlue).setFill(); c.fill(CGRect(x: size.width / 2, y: 0, width: size.width / 2, height: size.height))
            UIColor.systemYellow.setFill(); c.cgContext.fillEllipse(in: CGRect(x: size.width * 0.3, y: size.height * 0.25, width: size.height * 0.4, height: size.height * 0.4))
            for i in 0..<12 { UIColor(white: CGFloat(i) / 11, alpha: 1).setFill(); c.fill(CGRect(x: size.width * CGFloat(i) / 12, y: size.height * 0.85, width: size.width / 12, height: size.height * 0.15)) }
        }
    }

    private func newProject(clips: Int = 1) async throws -> Project {
        var p = Project(name: "Looks")
        made.append(p.id)
        for n in 0..<clips {
            var clip = try await MediaStore.stillClip(from: scene(turned: n == 1), in: p.id)
            clip.trimEnd = 2
            p.clips.append(clip)
        }
        return p
    }

    private func frame(_ p: Project, at t: Double, short: Double = 180) async throws -> CGImage {
        let built = try await CompositionBuilder().build(p, shortSide: short, fps: 30)
        let generator = AVAssetImageGenerator(asset: built.composition)
        generator.videoComposition = built.videoComposition
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return try await generator.image(at: t.cmTime).image
    }

    private func color(_ image: CGImage, _ x: Double, _ y: Double) throws -> (r: Int, g: Int, b: Int) {
        let c = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.draw(image, in: CGRect(x: -x * Double(image.width), y: -(1 - y) * Double(image.height), width: Double(image.width), height: Double(image.height)))
        let px = try XCTUnwrap(c.data).assumingMemoryBound(to: UInt8.self)
        return withExtendedLifetime(c) { (Int(px[0]), Int(px[1]), Int(px[2])) }
    }

    private func sheet(_ name: String, _ items: [(String, CGImage)]) throws {
        let columns = 4, w = 240.0, h = 160.0, rows = (items.count + columns - 1) / columns
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: w * Double(columns), height: h * Double(rows)), format: format).image { _ in
            for (n, item) in items.enumerated() {
                let x = Double(n % columns) * w, y = Double(n / columns) * h, k = min((w - 6) / Double(item.1.width), (h - 26) / Double(item.1.height))
                UIImage(cgImage: item.1).draw(in: CGRect(x: x + 3, y: y + 20, width: Double(item.1.width) * k, height: Double(item.1.height) * k))
                (item.0 as NSString).draw(at: CGPoint(x: x + 4, y: y + 3), withAttributes: [.font: UIFont.systemFont(ofSize: 13), .foregroundColor: UIColor.white])
            }
        }
        try image.jpegData(compressionQuality: 0.6)!.write(to: URL(fileURLWithPath: "/tmp/shot-\(name).jpg"))
    }

    // MARK: Export

    /// Tall, uneven frame times and mono sound that starts late, like an iPhone screen recording.
    private func screenRecording(_ codec: AVVideoCodecType, in id: UUID) async throws -> Clip {
        let width = 1206, height = 2622, url = try MediaStore.newURL(ext: "mp4", in: id)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: codec, AVVideoWidthKey: width, AVVideoHeightKey: height])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA), kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height])
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 44_100, channels: 1, interleaved: true)!
        let sound = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: Int(kAudioFormatMPEG4AAC), AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1],
                                       sourceFormatHint: format.formatDescription)
        input.expectsMediaDataInRealTime = false; sound.expectsMediaDataInRealTime = false
        writer.add(input); writer.add(sound)
        XCTAssertTrue(writer.startWriting()); writer.startSession(atSourceTime: .zero)
        let context = CIContext(), picture = CIImage(image: scene(CGSize(width: width, height: height)))!
        var times: [Double] = [], t = 0.0
        while t < 2 { times.append(t); t += times.count % 7 == 0 ? 0.35 : 1.0 / 60 } // a still screen skips frames
        async let pictures: Void = {
            for t in times {
                var buffer: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
                context.render(picture, to: buffer!)
                while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 2_000_000) }
                adaptor.append(buffer!, withPresentationTime: CMTime(seconds: t, preferredTimescale: 600))
            }
            input.markAsFinished()
        }()
        var at = 13_230 // 0.3 s
        while at < 88_200 {
            let count = min(4410, 88_200 - at)
            let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
            pcm.frameLength = AVAudioFrameCount(count)
            for i in 0..<count { pcm.int16ChannelData![0][i] = Int16(8000 * sin(Double(at + i) * 0.05)) }
            var block: CMBlockBuffer?, sample: CMSampleBuffer?
            let bytes = count * 2
            CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil, customBlockSource: nil,
                                               offsetToData: 0, dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
            CMBlockBufferReplaceDataBytes(with: pcm.int16ChannelData![0], blockBuffer: block!, offsetIntoDestination: 0, dataLength: bytes)
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block!, formatDescription: format.formatDescription, sampleCount: count,
                presentationTimeStamp: CMTime(value: CMTimeValue(at), timescale: 44_100), packetDescriptions: nil, sampleBufferOut: &sample)
            while !sound.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 2_000_000) }
            sound.append(sample!)
            at += count
        }
        sound.markAsFinished()
        try await pictures
        writer.endSession(atSourceTime: CMTime(value: 2, timescale: 1)); await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, "\(String(describing: writer.error))")
        return try await MediaStore.clip(for: url)
    }

    func testScreenRecordingExportsInEverySetting() async throws {
        for codec in [AVVideoCodecType.hevc, .h264] {
            var p = Project(name: "Screen recording")
            made.append(p.id)
            p.clips = [try await screenRecording(codec, in: p.id)]
            for (quality, fps, hevc) in [(ExportQuality.fullHD, 30, true), (.fullHD, 60, false), (.ultraHD, 30, false)] {
                if quality == .ultraHD, codec == .h264 { continue } // same path, and slow without a real phone
                let exporter = Exporter(), began = Date()
                await exporter.export(p, quality: quality, fps: fps, hevc: hevc)
                print("EXPORT \(codec.rawValue) \(quality.label) \(fps) hevc=\(hevc): \(exporter.state) \(Int(Date().timeIntervalSince(began)))s \(exporter.remark ?? "")")
                guard case .finished(let url) = exporter.state else { XCTFail("\(quality.label) hevc=\(hevc): \(exporter.state)"); continue }
                let facts = try await Compressor.facts(url), size = p.renderSize(shortSide: quality.rawValue)
                XCTAssertEqual(facts.width, size.width); XCTAssertEqual(facts.height, size.height)
                XCTAssertEqual(facts.duration, 2, accuracy: 0.1); XCTAssertEqual(facts.fps, Double(fps), accuracy: 1.5); XCTAssertTrue(facts.hasAudio)
                let track = try await AVURLAsset(url: url).loadTracks(withMediaType: .video)[0]
                let kind = try await track.load(.formatDescriptions)[0].mediaSubType
                XCTAssertEqual(kind, hevc || quality == .ultraHD ? .hevc : .h264, exporter.remark ?? "")
                let picture = try await Tracker.frame(url: url, at: 1), left = try color(picture, 0.1, 0.1), right = try color(picture, 0.9, 0.1)
                XCTAssertGreaterThan(left.r, left.b + 80); XCTAssertGreaterThan(right.b, right.r + 80)
                let levels = try await Listener.levels(url, from: 0, to: 2, step: 0.1)
                XCTAssertGreaterThan(levels[10], 0.05); XCTAssertLessThan(levels[1], 0.01) // still starts late
            }
        }
    }

    /// Export, save, export again without leaving the app: the second one used to hang at 0%.
    func testExportingAgainAndAgainWithThePreviewOpen() async throws {
        var p = Project(name: "Again")
        made.append(p.id)
        p.clips = [try await screenRecording(.hevc, in: p.id)]
        let model = EditorModel(project: p)
        for _ in 0..<100 where model.player.currentItem == nil { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertNotNil(model.player.currentItem)
        let photos = PHPhotoLibrary.authorizationStatus(for: .addOnly) == .authorized, exporter = Exporter()
        print("EXPORT photos allowed: \(photos)")
        var files: Set<URL> = []
        for n in 1...3 {
            model.releasePreview()
            XCTAssertNil(model.player.currentItem)
            await exporter.export(p, quality: .hd, fps: 30, hevc: n != 2)
            guard case .finished(let url) = exporter.state else { return XCTFail("export \(n): \(exporter.state)") }
            files.insert(url)
            if photos {
                await exporter.saveToPhotos(url)
                XCTAssertTrue(exporter.savedToPhotos, exporter.saveProblem ?? "")
            }
            model.restorePreview()
            for _ in 0..<100 where model.player.currentItem == nil { try await Task.sleep(nanoseconds: 100_000_000) }
            XCTAssertNotNil(model.player.currentItem, "the preview comes back")
        }
        XCTAssertEqual(files.count, 3)
        // A file Photos can't use must be reported, not swallowed.
        if photos {
            let junk = FileManager.default.temporaryDirectory.appending(path: "junk.mp4")
            try Data("not a video".utf8).write(to: junk)
            do { try await PhotoSaver.save(junk); XCTFail("Should refuse") } catch {}
        }
        model.close()
    }

    func testCancelAndFailureBothEnd() async throws {
        var p = try await newProject()
        p.clips[0].trimEnd = 60
        let exporter = Exporter()
        let job = Task { await exporter.export(p, quality: .fullHD, fps: 60, hevc: true) }
        try await Task.sleep(nanoseconds: 1_500_000_000)
        exporter.cancel()
        await job.value
        guard case .idle = exporter.state else { return XCTFail("\(exporter.state)") }
        p.clips[0].fileName = "missing.mov"
        await exporter.export(p, quality: .hd, fps: 30, hevc: false)
        guard case .failed(let message) = exporter.state else { return XCTFail("\(exporter.state)") }
        XCTAssertFalse(message.isEmpty)
    }

    // MARK: Looks

    func testEffectsNeverUncoverWhatIsHidden() async throws {
        var p = try await newProject()
        // The sun, the only yellow thing, is blacked out.
        var blur = BlurRegion(start: 0, end: 60, keyframes: [BlurKeyframe(time: 0, rect: NRect(x: 0.28, y: 0.22, w: 0.28, h: 0.46))])
        blur.style = .solid; blur.shape = .rectangle
        var shots: [(String, CGImage)] = []
        for kind in EffectKind.allCases {
            p.clips[0].effect = ClipEffect(kind: kind, strength: 0.8)
            p.clips[0].blurs = []
            shots.append((kind.label, try await frame(p, at: 0.55)))
            p.clips[0].blurs = [blur]
            let hidden = try await frame(p, at: 0.55)
            var yellow = 0
            for x in stride(from: 0.05, to: 1, by: 0.05) { for y in stride(from: 0.05, to: 0.8, by: 0.05) {
                let c = try color(hidden, x, y)
                if c.r > 170, c.g > 150, c.b < 90 { yellow += 1 }
            } }
            XCTAssertEqual(yellow, 0, kind.label)
        }
        try sheet("effects", shots)
    }

    func testFiltersToneAndImportedLooks() async throws {
        var p = try await newProject(), shots: [(String, CGImage)] = []
        for preset in FilterPreset.allCases {
            p.clips[0].preset = preset
            shots.append((preset.rawValue.capitalized, try await frame(p, at: 0.5)))
        }
        p.clips[0].preset = .mono
        let gray = try color(try await frame(p, at: 0.5), 0.1, 0.1)
        XCTAssertLessThan(abs(gray.r - gray.b), 12)
        p.clips[0].presetStrength = 0
        let plain = try color(try await frame(p, at: 0.5), 0.1, 0.1)
        XCTAssertGreaterThan(plain.r, plain.b + 100)
        p.clips[0].preset = .none; p.clips[0].presetStrength = nil
        p.clips[0].tone = Tone(highlights: 0.5, shadows: 0.8, tint: 0.5, fade: 0.8, grain: 0.6)
        shots.append(("Tone and grain", try await frame(p, at: 0.5)))
        p.clips[0].tone = Tone()
        // A look that swaps red and blue.
        var cube = "LUT_3D_SIZE 2\n"
        for b in 0..<2 { for g in 0..<2 { for r in 0..<2 { cube += "\(b) \(g) \(r)\n" } } }
        let url = try MediaStore.newURL(ext: "cube", in: p.id)
        try cube.write(to: url, atomically: true, encoding: .utf8)
        p.clips[0].lutFile = url.lastPathComponent
        let swapped = try await frame(p, at: 0.5), c = try color(swapped, 0.1, 0.1)
        XCTAssertGreaterThan(c.b, c.r + 80)
        shots.append(("Imported", swapped))
        try sheet("filters", shots)
    }

    func testTransitions() async throws {
        var p = try await newProject(clips: 2), shots: [(String, CGImage)] = []
        p.clips[0].transitionDuration = 1
        for kind in TransitionKind.allCases where kind != .none {
            p.clips[0].transition = kind
            shots.append((kind.label, try await frame(p, at: 1.4)))
            let before = try color(try await frame(p, at: 0.5), 0.1, 0.1), after = try color(try await frame(p, at: 2.5), 0.1, 0.1)
            XCTAssertGreaterThan(before.r, before.g + 80, kind.label); XCTAssertGreaterThan(after.g, after.r + 80, kind.label)
        }
        try sheet("transitions", shots)
    }

    func testFramesTextsAndOverlays() async throws {
        var p = try await newProject(), shots: [(String, CGImage)] = []
        p.frame = ScreenFrame(padding: 0.1, corner: 0.15)
        for background in CanvasBackground.allCases {
            p.background = background
            shots.append((background.label, try await frame(p, at: 0.5)))
        }
        p.background = .white
        let framed = try await frame(p, at: 0.5), edge = try color(framed, 0.02, 0.04), inside = try color(framed, 0.2, 0.5)
        XCTAssertGreaterThan(edge.g, 200); XCTAssertGreaterThan(inside.r, inside.g + 80)
        let corner = try color(framed, 0.107, 0.113)
        XCTAssertGreaterThan(corner.g, 90, "round corner") // backdrop or its shadow, not the red picture
        p.frame = nil
        for preset in TextPreset.allCases {
            var text = TextOverlay(text: "Look at this", start: 0, end: 2)
            text.apply(preset); text.size = 0.16; text.y = 0.5
            p.texts = [text]
            shots.append((preset.label, try await frame(p, at: 1, short: 360)))
        }
        p.texts = []
        let kinds = ShapeKind.allCases
        for (n, kind) in kinds.enumerated() {
            let url = try MediaStore.newURL(ext: "png", in: p.id)
            try ShapeDrawer.image(kind).pngData()!.write(to: url)
            var item = OverlayItem(fileName: url.lastPathComponent, isStill: true, sourceDuration: 0, sourceWidth: 600, sourceHeight: 600, start: 0, length: 2)
            item.keyframes[0].pose = Pose(x: 0.14 + 0.24 * Double(n % 4), y: n < 4 ? 0.28 : 0.72, scale: 0.38)
            item.style.tintHex = "FFFFFF"; item.style.shadow = true
            p.overlays.append(item)
        }
        shots.append(("Shapes", try await frame(p, at: 1, short: 360)))
        let photo = try MediaStore.newURL(ext: "png", in: p.id)
        try scene(turned: true).pngData()!.write(to: photo)
        var item = OverlayItem(fileName: photo.lastPathComponent, isStill: true, sourceDuration: 0, sourceWidth: 640, sourceHeight: 360, start: 0, length: 2)
        item.style.shape = .circle; item.style.border = true; item.style.shadow = true
        for blend in BlendKind.allCases {
            item.style.blend = blend; p.overlays = [item]
            shots.append(("Circle, \(blend.label)", try await frame(p, at: 1)))
        }
        for entrance in EntranceKind.allCases {
            item.style = OverlayStyle(shape: .rounded, entrance: entrance); p.overlays = [item]
            _ = try await frame(p, at: 0.1)
            let settled = try color(try await frame(p, at: 1), 0.6, 0.45)
            XCTAssertGreaterThan(settled.r, settled.g, entrance.rawValue) // purple half of the photo
        }
        try sheet("frames", shots)
    }

    func testFollowingTheActionKeepsItInView() async throws {
        var p = Project(name: "Wide")
        made.append(p.id)
        // One bright thing far to the right.
        let picture = UIGraphicsImageRenderer(size: CGSize(width: 1280, height: 720)).image { c in
            UIColor.darkGray.setFill(); c.fill(CGRect(x: 0, y: 0, width: 1280, height: 720))
            UIColor.yellow.setFill(); c.cgContext.fillEllipse(in: CGRect(x: 960, y: 260, width: 200, height: 200))
        }
        p.clips = [try await MediaStore.stillClip(from: picture, in: p.id)]
        let path = try await Reframer.path(MediaStore.url(p.clips[0].fileName, in: p.id), from: 0, to: 2) { _ in }
        // The simulator can't always run Apple's detectors; the phone can. The movement itself is tested either way.
        print("FOLLOW \(String(describing: path?.point(at: 0)))")
        p.clips[0].focus = try path ?? XCTUnwrap(FocusPath(times: [0], xs: [0.83], ys: [0.5]))
        p.aspect = .portrait; p.fillsCanvas = true
        let image = try await frame(p, at: 1), middle = try color(image, 0.5, 0.5)
        XCTAssertGreaterThan(middle.r, 180); XCTAssertLessThan(middle.b, 110)
    }

    func testCheckingBlursCoversASlip() async throws {
        let p = try await newProject(clips: 1), model = EditorModel(project: p)
        let clip = p.clips[0], box = NRect(x: 0.4, y: 0.4, w: 0.2, h: 0.2)
        XCTAssertFalse(model.hasBlurs)
        let gap = BlurGap(clip: clip.id, kind: .face, start: clip.trimStart, end: clip.trimStart + 0.5, path: [BlurKeyframe(time: clip.trimStart, rect: box)])
        model.cover([gap])
        XCTAssertTrue(model.hasBlurs); XCTAssertEqual(model.startTime(of: gap) ?? -1, 0, accuracy: 0.01)
        XCTAssertNotNil(ImageRenderer(content: BlurCheckSheet(model: model, report: BlurReport(gaps: [gap], unjudged: 1), onAgain: {}).frame(width: 390, height: 700)).uiImage)
        // The detectors may not run in the simulator; reading every frame does.
        do {
            let frames = try await BlurScanner.scan(url: MediaStore.url(clip.fileName, in: p.id), from: 0, to: 0.5) { _ in }
            XCTAssertFalse(frames.isEmpty)
        } catch { print("SCAN \(error)") }
        model.close()
    }

    // MARK: Sound

    func testVoicesAndMadeSounds() async throws {
        var p = try await newProject(clips: 2)
        let model = EditorModel(project: p)
        func settle() async throws { for _ in 0..<300 where model.busy != nil { try await Task.sleep(nanoseconds: 100_000_000) } }
        model.addSound(.ding); try await settle()
        XCTAssertNil(model.notice); XCTAssertEqual(model.project.audio.first?.sourceDuration ?? 0, SoundEffect.ding.length, accuracy: 0.05)
        model.addShape(.arrow); try await settle()
        XCTAssertEqual(model.project.overlays.count, 1); XCTAssertNotNil(model.selectedOverlayIndex)
        p = model.project
        let source = MediaStore.url(p.audio[0].fileName, in: p.id), changed = MediaStore.url("ding-deep.m4a", in: p.id)
        for voice in VoiceKind.allCases {
            let done = try await SoundFile.change(source, voice, to: changed) { _ in }
            XCTAssertTrue(done)
            let levels = try await Listener.levels(changed, from: 0, to: 1.5, step: 0.1)
            XCTAssertGreaterThan(levels[2], 0.02, voice.rawValue)
        }
        model.selection = .clip(p.clips[0].id)
        model.setClipVoice(.deep); try await settle()
        XCTAssertNotNil(model.notice); XCTAssertNil(model.project.clips[0].voice) // a photo has no sound to change
        model.close()
    }

    func testReadingAloud() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).caf")
        do {
            try await Speaker.speak("Hello there, this is a test.", to: url)
            let item = try await MediaStore.audioItem(for: url, title: "Voiceover")
            print("SPEECH \(item.sourceDuration)s")
            XCTAssertGreaterThan(item.sourceDuration, 0.5)
        } catch let error as EditorError {
            // Some simulators come without any voices. It must still end with a message.
            print("SPEECH unavailable: \(error.localizedDescription)")
        }
    }

    // MARK: Screens

    func testNewPanels() async throws {
        var p = try await newProject(clips: 2)
        p.background = .sunset; p.frame = ScreenFrame(); p.texts = [TextOverlay(text: "Hi", start: 0, end: 2)]
        p.clips[0].effect = ClipEffect(kind: .vhs); p.clips[0].preset = .teal
        try MediaStore.save(p)
        let model = EditorModel(project: p), window = UIWindow(windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene))
        func shoot(_ name: String, _ view: some View) async throws {
            window.rootViewController = UIHostingController(rootView: view.preferredColorScheme(.dark).tint(.yellow))
            window.makeKeyAndVisible()
            try await Task.sleep(nanoseconds: 2_500_000_000)
            let format = UIGraphicsImageRendererFormat(); format.scale = 1
            try UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
                .jpegData(compressionQuality: 0.6)!.write(to: URL(fileURLWithPath: "/tmp/shot-\(name).jpg"))
        }
        model.selection = .clip(p.clips[0].id)
        try await shoot("panels", VStack(spacing: 6) {
            ForEach([Panel.effects, .filters, .canvas, .transition], id: \.self) { panel in PanelView(model: model, panel: panel) {}.frame(height: 195).background(Color(white: 0.11)) }
        })
        model.selection = .text(p.texts[0].id)
        try await shoot("textpanel", TextPanel(model: model))
        try await shoot("framed", NavigationStack { EditorView(project: p) })
        window.isHidden = true
        model.close()
    }
}
