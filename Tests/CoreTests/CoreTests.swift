import XCTest
@testable import CutboardCore

final class CoreTests: XCTestCase {
    func clip(_ d: Double, w: Double = 1920, h: Double = 1080) -> Clip {
        Clip(fileName: "a.mov", sourceDuration: d, sourceWidth: w, sourceHeight: h)
    }
    func project(_ clips: Clip...) -> Project {
        var p = Project(name: "t"); p.clips = clips; return p
    }
    func region(_ s: Double, _ e: Double, _ r: NRect = NRect(x: 0.1, y: 0.2, w: 0.3, h: 0.1)) -> BlurRegion {
        BlurRegion(start: s, end: e, keyframes: [BlurKeyframe(time: s, rect: r)])
    }
    func same(_ a: NRect, _ b: NRect, line: UInt = #line) {
        XCTAssertEqual(a.x, b.x, accuracy: 1e-9, line: line); XCTAssertEqual(a.y, b.y, accuracy: 1e-9, line: line)
        XCTAssertEqual(a.w, b.w, accuracy: 1e-9, line: line); XCTAssertEqual(a.h, b.h, accuracy: 1e-9, line: line)
    }

    func testSplitKeepsDurationAndBlurTiming() {
        var c = clip(10); c.speed = 2; c.trimStart = 2; c.blurs = [region(5, 7)]
        c.transition = .dissolve
        var p = project(c, clip(4))
        let before = p.duration
        XCTAssertNotNil(p.split(clip: 0, at: 2)) // source 6
        XCTAssertEqual(p.duration, before, accuracy: 1e-9)
        XCTAssertEqual(p.clips[0].trimEnd, 6); XCTAssertEqual(p.clips[1].trimStart, 6)
        XCTAssertEqual(p.clips[0].transition, .none); XCTAssertEqual(p.clips[1].transition, .dissolve)
        for t in stride(from: 0.05, to: 3.5, by: 0.1) {
            let i = p.clipIndex(at: t)!, s = p.sourceTime(clip: i, at: t)
            XCTAssertEqual(s, 2 + t * 2, accuracy: 1e-9)
            XCTAssertEqual(p.clips[i].blurs[0].isActive(at: s), s >= 5 && s < 7)
        }
        XCTAssertNotEqual(p.clips[0].blurs[0].id, p.clips[1].blurs[0].id)
    }

    func testSplitRefusesEdges() {
        var p = project(clip(5))
        XCTAssertNil(p.split(clip: 0, at: 0)); XCTAssertNil(p.split(clip: 0, at: 4.95))
        XCTAssertEqual(p.clips.count, 1)
    }

    func testBlurFollowsReorder() {
        var a = clip(3); a.blurs = [region(1, 2)]
        var p = project(a, clip(5))
        p.moveClip(from: 0, to: 1)
        XCTAssertEqual(p.spans[1].start, 5)
        XCTAssertTrue(p.clips[1].blurs[0].isActive(at: p.sourceTime(clip: 1, at: 6.5)))
        XCTAssertFalse(p.clips[1].blurs[0].isActive(at: p.sourceTime(clip: 1, at: 7.5)))
    }

    func testTransitionsOverlapAndNeverCollide() {
        var a = clip(4), b = clip(0.6); a.transition = .dissolve; a.transitionDuration = 1
        b.transition = .slide; b.transitionDuration = 1
        let p = project(a, b, clip(4)), s = p.spans
        XCTAssertEqual(s[0].overlapOut, 0.3, accuracy: 1e-9)
        XCTAssertEqual(s[1].start, 3.7, accuracy: 1e-9)
        XCTAssertGreaterThanOrEqual(s[1].duration + 1e-9, s[1].overlapIn + s[1].overlapOut)
        XCTAssertEqual(p.duration, 8.0, accuracy: 1e-9)
        var last = clip(2); last.transition = .wipe
        XCTAssertEqual(project(last).duration, 2)
    }

    func testTrimLimits() {
        var c = clip(5)
        c.trim(start: -3); XCTAssertEqual(c.trimStart, 0)
        c.trim(end: 99); XCTAssertEqual(c.trimEnd, 5)
        c.trim(start: 9); XCTAssertEqual(c.duration, 0.1, accuracy: 1e-9)
    }

    func testKeyframes() {
        var r = region(0, 10, NRect(x: 0, y: 0, w: 0.2, h: 0.2))
        r.setRect(NRect(x: 0.1, y: 0, w: 0.2, h: 0.2), at: 5)
        XCTAssertEqual(r.keyframes.count, 1); XCTAssertEqual(r.rect(at: 0).x, 0.1)
        r.addKeyframe(at: 4); r.setRect(NRect(x: 0.5, y: 0, w: 0.2, h: 0.2), at: 4)
        XCTAssertEqual(r.keyframes.count, 2); XCTAssertEqual(r.rect(at: 2).x, 0.3, accuracy: 1e-9)
        XCTAssertEqual(r.rect(at: 9).x, 0.5)
        r.applyTracking([BlurKeyframe(time: 3, rect: NRect(x: 0.9, y: 0, w: 0.1, h: 0.1))], from: 3)
        XCTAssertEqual(r.keyframes.map(\.time), [0, 3])
    }

    func testPlacementRoundTripsInEveryOrientation() {
        let box = NRect(x: 0.1, y: 0.2, w: 0.3, h: 0.1)
        for turns in -1...4 { for flip in [false, true] { for aspect in CanvasAspect.allCases { for fill in [false, true] {
            var c = clip(1); c.quarterTurns = turns; c.flipped = flip; c.zoom = 1.7; c.offsetX = 0.1; c.offsetY = -0.2
            c.crop = NRect(x: 0.2, y: 0.1, w: 0.5, h: 0.7)
            var p = project(c); p.aspect = aspect; p.fillsCanvas = fill
            let place = p.placement(of: c)
            same(place.toSource(place.toCanvas(box)), box)
            same(place.toCanvas(c.crop), place.visible)
        }}}}
    }

    func testClockwiseTurnMovesTopLeftToTopRight() {
        var c = clip(1); c.quarterTurns = 1
        let p = project(c)
        same(p.placement(of: c).toCanvas(NRect(x: 0, y: 0, w: 0.1, h: 0.2)), NRect(x: 0.8, y: 0, w: 0.2, h: 0.1))
        XCTAssertEqual(p.canvasRatio, 9.0 / 16, accuracy: 1e-9)
    }

    func testFitAndFill() {
        var p = project(clip(1)); p.aspect = .portrait
        XCTAssertEqual(p.placement(of: p.clips[0]).frame.w, 1)
        XCTAssertEqual(p.placement(of: p.clips[0]).frame.h, 81.0 / 256, accuracy: 1e-9)
        p.fillsCanvas = true
        XCTAssertEqual(p.placement(of: p.clips[0]).frame.h, 1)
        XCTAssertEqual(p.placement(of: p.clips[0]).frame.w, 256.0 / 81, accuracy: 1e-9)
        XCTAssertEqual(p.renderSize(shortSide: 1080), PixelSize(width: 1080, height: 1920))
    }

    func testFreezeKeepsBlur() {
        var c = clip(10); c.blurs = [region(0, 5), region(6, 9)]
        var p = project(c)
        p.insertFreeze(clip: 0, at: 4, fileName: "s.mov", stillDuration: 60)
        XCTAssertEqual(p.clips.count, 3); XCTAssertTrue(p.clips[1].isStill)
        XCTAssertEqual(p.clips[1].blurs.count, 1); XCTAssertTrue(p.clips[1].blurs[0].isActive(at: 1.9))
        XCTAssertEqual(p.duration, 12, accuracy: 1e-9)
    }

    func testStructureIgnoresVisualEdits() {
        var p = project(clip(5)); let before = p.structure
        p.clips[0].blurs = [region(0, 1)]; p.clips[0].preset = .noir; p.clips[0].volume = 0; p.texts = [TextOverlay(start: 0, end: 1)]
        XCTAssertEqual(p.structure, before)
        p.clips[0].speed = 2; XCTAssertNotEqual(p.structure, before)
    }

    func testSaveRoundTrip() throws {
        var c = clip(3); c.blurs = [region(0, 1)]
        var p = project(c); p.modified = Date(timeIntervalSinceReferenceDate: 1000)
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(p)), p)
    }

    func testSpeedCurveMapsBothWaysAndSurvivesSplit() {
        var c = clip(12); c.speed = 2
        c.curve = SpeedCurve(start: 0, end: 12, rates: CurvePreset.bullet.rates)
        c.blurs = [region(4, 6)]
        let expected = CurvePreset.bullet.rates.reduce(0) { $0 + 1 / (2 * $1) }
        XCTAssertEqual(c.duration, expected, accuracy: 1e-9)
        for t in stride(from: 0, to: c.duration, by: 0.07) {
            XCTAssertEqual(c.localTime(atSource: c.sourceTime(atLocal: t)), t, accuracy: 1e-9)
        }
        var p = project(c)
        XCTAssertNotNil(p.split(clip: 0, at: expected / 3))
        XCTAssertEqual(p.duration, expected, accuracy: 1e-9)
        XCTAssertEqual(p.sourceTime(clip: 1, at: expected * 0.7), c.sourceTime(atLocal: expected * 0.7), accuracy: 1e-9)
    }

    func testReverseMirrorsBlurAndCurve() {
        var c = clip(10); c.trimStart = 2; c.trimEnd = 8
        c.curve = SpeedCurve(start: 0, end: 12, rates: CurvePreset.rampUp.rates)
        c.blurs = [region(3, 4), region(9, 10)]
        c.blurs[0].addKeyframe(at: 4, rect: NRect(x: 0.6, y: 0, w: 0.1, h: 0.1))
        let r = c.reversed(fileName: "r.mov", sourceDuration: 6)
        XCTAssertEqual(r.duration, c.duration, accuracy: 1e-9)
        XCTAssertEqual(r.blurs.count, 1)
        for t in stride(from: 0.01, to: c.duration, by: 0.1) {
            let a = c.sourceTime(atLocal: t), b = r.sourceTime(atLocal: c.duration - t)
            XCTAssertEqual(a, 8 - b, accuracy: 1e-6)
            same(c.blurs[0].rect(at: a), r.blurs[0].rect(at: 8 - a))
            XCTAssertEqual(c.blurs[0].isActive(at: a), r.blurs[0].isActive(at: 8 - a))
        }
    }

    func testGreenScreenKeepsPeople() {
        let k = Cutout(mode: .greenScreen)
        XCTAssertEqual(k.key(r: 0, g: 1, b: 0).a, 0)
        XCTAssertEqual(k.key(r: 0.1, g: 0.7, b: 0.15).a, 0)
        XCTAssertEqual(k.key(r: 0.85, g: 0.6, b: 0.45).a, 1)
        XCTAssertEqual(k.key(r: 0.3, g: 0.2, b: 0.15).a, 1)
        XCTAssertEqual(k.key(r: 1, g: 1, b: 1).a, 1); XCTAssertEqual(k.key(r: 0, g: 0, b: 0).a, 1)
        XCTAssertEqual(k.key(r: 0.5, g: 0.6, b: 0.4).g, 0.5)
    }

    func testOverlayRetimeAndMotion() {
        var o = OverlayItem(fileName: "o.mov", isStill: false, sourceDuration: 10, sourceWidth: 100, sourceHeight: 100,
                            start: 5, trimStart: 1, length: 4)
        o.retime(start: 3, end: 9)
        XCTAssertEqual([o.start, o.trimStart, o.length], [4, 0, 5])
        o.retime(start: 6, end: 11); XCTAssertEqual([o.start, o.trimStart, o.length], [6, 0, 5])
        o.retime(start: 6, end: 30); XCTAssertEqual(o.length, 10)
        o.addKeyframe(at: 2); o.setPose(Pose(x: 1), at: 2)
        XCTAssertEqual(o.pose(at: 0).x, 0.5); XCTAssertEqual(o.pose(at: 1).x, 0.75, accuracy: 1e-9); XCTAssertEqual(o.pose(at: 3).x, 1)
    }

    func testCaptionLines() {
        let w = [("Hello", 0.0, 0.3), ("there.", 0.3, 0.6), ("This", 0.7, 0.9), ("is", 0.9, 1.0), ("late", 3.0, 3.2)]
            .map { SpokenWord(text: $0.0, start: $0.1, end: $0.2) }
        let lines = SpeechTools.lines(w)
        XCTAssertEqual(lines.map(\.text), ["Hello there.", "This is", "late"])
        for (a, b) in zip(lines, lines.dropFirst()) { XCTAssertLessThanOrEqual(a.end, b.start) }
    }

    func testCutSilence() {
        let levels = Array(repeating: 0.2, count: 20) + Array(repeating: 0.001, count: 40) + Array(repeating: 0.2, count: 20)
        let r = SpeechTools.loudRanges(levels, step: 0.05, offset: 2)!
        XCTAssertEqual(r.count, 2)
        XCTAssertEqual(r[0].upperBound, 3.12, accuracy: 1e-9); XCTAssertEqual(r[1].lowerBound, 4.88, accuracy: 1e-9)
        XCTAssertNil(SpeechTools.loudRanges(Array(repeating: 0.2, count: 50), step: 0.05, offset: 0))
        XCTAssertNil(SpeechTools.loudRanges(Array(repeating: 0, count: 50), step: 0.05, offset: 0))
        var c = clip(10); c.trimStart = 2; c.trimEnd = 6; c.blurs = [region(4, 6)]
        var p = project(c); p.keep(r, ofClip: 0)
        XCTAssertEqual(p.clips.count, 2); XCTAssertEqual(p.duration, 2.24, accuracy: 1e-9)
        XCTAssertTrue(p.clips[1].blurs[0].isActive(at: p.sourceTime(clip: 1, at: 1.5)))
    }

    func testCompressionPlans() {
        // One minute of 4K30 phone video, 400 MB.
        let v = VideoFacts(bytes: 400e6, duration: 60, width: 3840, height: 2160, fps: 30, hasAudio: true)
        let plans = CompressionLevel.allCases.map { CompressionPlan(v, level: $0)! }
        XCTAssertEqual(plans.map { $0.estimatedBytes / 1e6 }.map { $0.rounded() }, [240, 140, 60])
        XCTAssertEqual(plans[0].height, 2160)
        for p in plans {
            XCTAssertEqual((p.videoBitrate + p.audioBitrate) * 60 / 8, p.estimatedBytes, accuracy: 1)
            XCTAssertEqual(Double(p.width) / Double(p.height), 16.0 / 9, accuracy: 0.01)
            XCTAssertEqual(p.width % 2 + p.height % 2, 0)
        }
        let small = CompressionPlan(v, level: .better, limit: 10e6)!
        XCTAssertLessThan(small.estimatedBytes, 10e6); XCTAssertLessThan(small.height, 1080)
        // A limit above the original still shrinks; an impossible one is refused; nothing is enlarged.
        XCTAssertLessThan(CompressionPlan(v, level: .better, limit: 500e6)!.estimatedBytes, v.bytes)
        var long = v; long.duration = 7200
        XCTAssertNil(CompressionPlan(long, level: .smallest, limit: 10e6))
        let tiny = VideoFacts(bytes: 5e6, duration: 30, width: 320, height: 240, fps: 30, hasAudio: false)
        XCTAssertEqual(CompressionPlan(tiny, level: .better)!.width, 320)
    }

    func testCropShapesTheCanvasAndNeverStretches() {
        var c = clip(1); c.crop = NRect(x: 0.25, y: 0, w: 0.5, h: 1)
        var p = project(c)
        XCTAssertEqual(p.canvasRatio, 8.0 / 9, accuracy: 1e-9)
        same(p.placement(of: c).visible, .full)
        same(p.placement(of: c).frame, NRect(x: -0.5, y: 0, w: 2, h: 1))
        p.aspect = .square
        let f = p.placement(of: c).frame
        XCTAssertEqual(f.w / f.h, 16.0 / 9, accuracy: 1e-9)
    }

    func testCropDragging() {
        let r = NRect(x: 0.2, y: 0.2, w: 0.6, h: 0.6)
        same(CropMath.drag(r, [], dx: 0.5, dy: -0.5), NRect(x: 0.4, y: 0, w: 0.6, h: 0.6))
        same(CropMath.drag(r, [.left, .top], dx: 0.1, dy: 0.2), NRect(x: 0.3, y: 0.4, w: 0.5, h: 0.4))
        same(CropMath.drag(r, .right, dx: 9, dy: 9), NRect(x: 0.2, y: 0.2, w: 0.8, h: 0.6))
        for grip: CropGrip in [[.left, .top], [.right, .top], [.left, .bottom], [.right, .bottom]] {
            for d in stride(from: -1.0, through: 1, by: 0.13) { for ratio in [0.4, 1, 2.2] {
                let q = CropMath.drag(CropMath.fitted(ratio: ratio, around: r), grip, dx: d, dy: d / 3, ratio: ratio)
                XCTAssertEqual(q.w / q.h, ratio, accuracy: 1e-9)
                XCTAssertGreaterThan(q.w, 0.03)
                XCTAssertTrue(q.x > -1e-9 && q.y > -1e-9 && q.x + q.w < 1 + 1e-9 && q.y + q.h < 1 + 1e-9)
            }}
        }
    }

    func testDropIndex() {
        let p = project(clip(2), clip(4), clip(2)) // middles at 1, 4, 7
        XCTAssertEqual(p.dropIndex(moving: 0, to: 0), 0); XCTAssertEqual(p.dropIndex(moving: 0, to: 5), 1)
        XCTAssertEqual(p.dropIndex(moving: 0, to: 9), 2); XCTAssertEqual(p.dropIndex(moving: 2, to: 0.5), 0)
    }

    /// Projects already on people's phones must keep opening. New stored fields have to be optional.
    func testProjectsFromFirstReleaseStillOpen() throws {
        let json = """
        {"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"Old","modified":0,"texts":[],"audio":[],"overlays":[],
         "aspect":"original","background":"black","fillsCanvas":false,"clips":[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FE",
         "fileName":"a.mov","isStill":false,"sourceDuration":5,"sourceWidth":1920,"sourceHeight":1080,"trimStart":0,"trimEnd":5,
         "speed":1,"volume":1,"quarterTurns":0,"flipped":false,"zoom":1,"offsetX":0,"offsetY":0,"preset":"none",
         "adjustments":{"exposure":0,"brightness":0,"contrast":1,"saturation":1,"warmth":0,"sharpness":0,"vignette":0},
         "cutout":{"mode":"none","colorHex":"00FF00","tolerance":0.35,"softness":0.2},
         "blurs":[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FD","style":"blur","shape":"ellipse","strength":0.6,"feather":0.15,
         "margin":0.1,"start":0,"end":5,"keyframes":[{"time":0,"rect":{"x":0,"y":0,"w":1,"h":1}}]}],
         "transition":"none","transitionDuration":0.5}]}
        """
        let p = try JSONDecoder().decode(Project.self, from: Data(json.utf8))
        XCTAssertEqual(p.clips[0].crop, .full); XCTAssertEqual(p.duration, 5)
    }

    func testNewTextIsFullyVisibleWhereThePlayheadLands() {
        for length in [0.2, 1, 3] { for caption in [false, true] { for animation in TextAnimation.allCases {
            var t = TextOverlay(start: 2, end: 2 + length)
            t.isCaption = caption; t.animation = animation
            XCTAssertEqual(t.opacity(at: t.settledTime), 1, accuracy: 1e-9)
        }}}
    }
}
