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
        var px = [UInt8](repeating: 0, count: 4)
        let c = CGContext(data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.draw(image, in: CGRect(x: -x * Double(image.width), y: -(1 - y) * Double(image.height),
                                 width: Double(image.width), height: Double(image.height)))
        return (Int(px[0]), Int(px[1]), Int(px[2]))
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
