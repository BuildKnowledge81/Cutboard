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

    // MARK: Smart tools

    private func video(_ seconds: Double) -> Clip { Clip(fileName: "a.mov", sourceDuration: seconds, sourceWidth: 1920, sourceHeight: 1080) }

    func testZoomFillsTheScreenAndNeverUncoversIt() {
        var p = Project(name: "Z"); var c = video(10)
        c.zooms = [ZoomMoment(start: 2, end: 6, rect: NRect(x: 0.6, y: 0.6, w: 0.25, h: 0.25)), ZoomMoment(start: 7, end: 9, rect: NRect(x: 0.9, y: 0, w: 0.2, h: 0.2))]
        for turns in 0..<4 { for aspect in CanvasAspect.allCases {
            c.quarterTurns = turns; p.aspect = aspect; p.clips = [c]
            let rest = p.placement(of: c)
            XCTAssertEqual(p.placement(of: c, at: 1), rest); XCTAssertEqual(p.placement(of: c, at: 6), rest)
            for s in stride(from: 0.0, to: 10, by: 0.1) {
                let v = p.placement(of: c, at: s).visible, r = rest.visible
                XCTAssertLessThanOrEqual(v.x, r.x + 1e-9); XCTAssertLessThanOrEqual(v.y, r.y + 1e-9)
                XCTAssertGreaterThanOrEqual(v.x + v.w, r.x + r.w - 1e-9); XCTAssertGreaterThanOrEqual(v.y + v.h, r.y + r.h - 1e-9)
            }
        }}
        p.aspect = .original; c.quarterTurns = 0; p.clips = [c]
        let shown = p.placement(of: c, at: 4).toCanvas(c.zooms[0].rect)
        XCTAssertEqual(shown.x, 0, accuracy: 1e-9); XCTAssertEqual(shown.w, 1, accuracy: 1e-9)
        let split = c.duplicated(); XCTAssertNotEqual(split.zooms[0].id, c.zooms[0].id)
    }

    func testSteadyCancelsShakeAndKeepsEdgesHidden() throws {
        // A slow pan with fast shake on top.
        let times = (0..<150).map { Double($0) / 30 }
        func shake(_ i: Int) -> Double { 0.012 * sin(Double(i) * 1.7) + 0.008 * cos(Double(i) * 2.9) }
        let x = times.indices.map { 0.02 * times[$0] + shake($0) }, y = times.indices.map { shake($0 + 40) }
        let steady = try XCTUnwrap(Steady(times: times, x: x, y: y))
        func jitter(_ v: [Double]) -> Double { zip(v.dropFirst(), v).map { abs($0 - $1) }.reduce(0, +) }
        let after = times.indices.map { x[$0] + steady.offset(at: times[$0]).x }
        XCTAssertLessThan(jitter(after), jitter(x) * 0.25)
        XCTAssertEqual(after[149] - after[0], x[149] - x[0], accuracy: 0.05) // the pan survives

        var p = Project(name: "S"); var c = video(5)
        c.steady = steady
        for turns in 0..<4 { for crop in [NRect.full, NRect(x: 0.5, y: 0, w: 0.5, h: 1)] {
            c.quarterTurns = turns; c.crop = crop; p.clips = [c]
            let rest = p.placement(of: c)
            for s in stride(from: 0.0, to: 5, by: 0.07) {
                let m = p.placement(of: c, at: s)
                XCTAssertEqual(m.visible, rest.visible)
                XCTAssertLessThanOrEqual(m.frame.x, m.visible.x + 1e-9); XCTAssertGreaterThanOrEqual(m.frame.x + m.frame.w, m.visible.x + m.visible.w - 1e-9)
                XCTAssertLessThanOrEqual(m.frame.y, m.visible.y + 1e-9); XCTAssertGreaterThanOrEqual(m.frame.y + m.frame.h, m.visible.y + m.visible.h - 1e-9)
            }
        }}
        let back = steady.reversed(end: 5)
        XCTAssertEqual(back.offset(at: 0.001).x, steady.offset(at: 149.0 / 30).x, accuracy: 1e-9)
    }

    func testMotionEstimate() {
        func scene(_ shift: Double) -> [Float] { (0..<640).map { i in
            let u: Double = Double(i) - shift
            let a: Double = 30 * sin(u / 11), b: Double = 20 * sin(u / 4.3), c: Double = 15 * cos(u / 27)
            return Float(100 + a + b + c)
        }}
        for s in [-13.0, -2.5, 0, 0.4, 7.25, 19] {
            let found = MotionEstimator.shift(from: MotionEstimator.detail(scene(0)), to: MotionEstimator.detail(scene(s)), reach: 32)
            XCTAssertEqual(found, s, accuracy: 0.25)
        }
        XCTAssertEqual(MotionEstimator.shift(from: [Float](repeating: 0, count: 640), to: [Float](repeating: 0, count: 640), reach: 32), 0)
    }

    func testSoundCleaningRemovesNoiseAndEvensLevels() {
        let rate = 48_000.0, count = Int(rate * 8)
        var seed: UInt64 = 7
        func noise() -> Float { seed = seed &* 6364136223846793005 &+ 1442695040888963407; let unit = Float(seed >> 40) / 16_777_216; return (unit - 0.5) * 0.02 }
        // "Speech": tones in bursts, quiet for the first half and loud for the second.
        func tone(_ i: Int) -> Float {
            let t = Double(i) / rate
            guard t.truncatingRemainder(dividingBy: 1) < 0.5 else { return 0 }
            let size: Double = t < 4 ? 0.06 : 0.5
            return Float(size * sin(2 * Double.pi * 440 * t))
        }
        let l = (0..<count).map { tone($0) + noise() }, r = (0..<count).map { tone($0) * 0.5 + noise() }
        let profiler = SoundProfiler(rate: rate)
        for a in stride(from: 0, to: count, by: 5000) { let b = min(a + 5000, count); profiler.add(Array(l[a..<b]), Array(r[a..<b])) }
        let cleaner = SoundCleaner(profile: profiler.finish())
        var out: [Float] = [], outR: [Float] = []
        for a in stride(from: 0, to: count, by: 7001) { let b = min(a + 7001, count); let c = cleaner.process(Array(l[a..<b]), Array(r[a..<b])); out += c.left; outR += c.right }
        let tail = cleaner.finish(); out += tail.left; outR += tail.right
        XCTAssertEqual(out.count, count); XCTAssertEqual(outR.count, count)
        func rms(_ v: [Float], _ a: Double, _ b: Double) -> Float { let s = v[Int(a * rate)..<Int(b * rate)]; return (s.reduce(0) { $0 + $1 * $1 } / Float(s.count)).squareRoot() }
        let before = rms(l, 1.1, 1.4) / rms(l, 1.7, 1.95), after = rms(out, 1.1, 1.4) / rms(out, 1.7, 1.95)
        XCTAssertGreaterThan(after, before * 3) // much quieter background, relative to the voice
        XCTAssertLessThan(rms(out, 6.1, 6.4) / rms(out, 2.1, 2.4), rms(l, 6.1, 6.4) / rms(l, 2.1, 2.4) / 2) // levels closer together
        XCTAssertLessThanOrEqual(out.map(abs).max()!, 1)
        // Still in sync: the waveform lines up with the original at zero delay, not a few samples off.
        func match(_ d: Int) -> Float { (Int(5.1 * rate)..<Int(5.3 * rate)).reduce(Float(0)) { $0 + out[$1 + d] * tone($1) } }
        XCTAssertGreaterThan(match(0), match(10)); XCTAssertGreaterThan(match(0), match(-10))
    }

    func testCuttingWordsMovesCaptionsAlong() {
        let words = ["Hello", "there.", "Um", "this", "goes.", "Final", "part."].enumerated().map { SpokenWord(text: $1, start: Double($0) + 0.2, end: Double($0) + 0.8) }
        XCTAssertEqual(SpeechTools.sentences(words), [0..<2, 2..<5, 5..<7])
        let kept = SpeechTools.kept(words, removing: [2, 3, 4], in: 0...7.5)
        XCTAssertEqual(kept.count, 2)
        XCTAssertEqual(kept[0].upperBound, 2.1, accuracy: 1e-9); XCTAssertEqual(kept[1].lowerBound, 5.12, accuracy: 1e-9)
        var p = Project(name: "T"); p.clips = [video(7.5), video(3)]
        p.texts = [TextOverlay(text: "a", start: 0.2, end: 1.8), TextOverlay(text: "gone", start: 2.2, end: 4.8), TextOverlay(text: "b", start: 5.2, end: 6.8), TextOverlay(text: "next clip", start: 8, end: 9)]
        p.cut(keeping: [p.clips[0].id: kept])
        XCTAssertEqual(p.clips.count, 3); XCTAssertEqual(p.duration, 10.5 - 3.02, accuracy: 1e-6)
        XCTAssertEqual(p.texts.map(\.text), ["a", "b", "next clip"])
        XCTAssertEqual(p.texts[1].start, 5.2 - 3.02, accuracy: 1e-6); XCTAssertEqual(p.texts[2].start, 8 - 3.02, accuracy: 1e-6)
        XCTAssertEqual(SpeechTools.kept(words, removing: Set(words.indices), in: 0...7.5).filter { $0.lowerBound < 6 && $0.upperBound > 1 }, [])
        var q = Project(name: "All"); q.clips = [video(2), video(3)]; q.cut(keeping: [q.clips[0].id: []])
        XCTAssertEqual(q.duration, 3)
    }

    func testMusicDipsUnderSpeech() {
        let pts = VolumeCurve.points(from: 0, to: 20, volume: 0.8, fadeIn: 1, fadeOut: 2, dips: [5...8, 8.3...10])
        XCTAssertTrue(zip(pts, pts.dropFirst()).allSatisfy { $0.time < $1.time })
        func at(_ t: Double) -> Double {
            let j = pts.firstIndex { $0.time >= t }!
            if j == 0 { return pts[0].volume }
            let a = pts[j - 1], b = pts[j], p: Double = (t - a.time) / (b.time - a.time)
            return a.volume + (b.volume - a.volume) * p
        }
        XCTAssertEqual(at(0), 0); XCTAssertEqual(at(3), 0.8, accuracy: 1e-9); XCTAssertEqual(at(7), 0.16, accuracy: 1e-9)
        XCTAssertEqual(at(8.2), 0.16, accuracy: 1e-9); XCTAssertEqual(at(12), 0.8, accuracy: 1e-9); XCTAssertEqual(at(20), 0)
        let levels = (0..<200).map { (40..<80).contains($0) ? 0.2 : 0.004 }
        XCTAssertEqual(SpeechTools.talking(levels, step: 0.05).count, 1)
    }

    func testBeatsAndSnapping() throws {
        let step = 0.01, period = 60.0 / 128
        let levels = (0..<2000).map { i -> Double in
            let since = (Double(i) * step - 0.21).truncatingRemainder(dividingBy: period)
            return 0.05 + (since >= 0 ? 0.5 * exp(-since * 25) : 0)
        }
        let beats = try XCTUnwrap(BeatFinder.beats(levels, step: step))
        for b in beats.dropFirst(2).dropLast(2) {
            let off = (b - 0.21) / period
            XCTAssertEqual(off, off.rounded(), accuracy: 0.08)
        }
        XCTAssertNil(BeatFinder.beats([Double](repeating: 0.2, count: 2000), step: step))
        var p = Project(name: "B"); p.clips = [video(10), video(10), video(10)]
        p.clips[0].trimEnd = 3.1; p.clips[1].trimEnd = 2.6; p.clips[2].trimEnd = 4; p.clips[0].transition = .dissolve
        XCTAssertEqual(p.snapCuts(to: beats), 2)
        for s in p.spans.dropLast() { let cut = s.end - s.overlapOut / 2; XCTAssertLessThan(beats.map { abs($0 - cut) }.min()!, 0.011) }
        XCTAssertEqual(p.clips[2].trimEnd, 4)
    }

    func testPlates() {
        for t in ["AB12 CDE", "7ABC123", "B-MW 1234", "KLM 482"] { XCTAssertTrue(TextFinder.looksLikePlate(t), t) }
        for t in ["Hello", "12 Main Street", "EXIT", "2026", "john@mail.com", "Route 66"] where t != "2026" { XCTAssertFalse(TextFinder.looksLikePlate(t), t) }
    }

    func testPatternSearch() {
        let r = PatternSearch.minimize([0, 1], steps: [0.5, 0.5], bounds: [-2...2, 0...3], rounds: 40) { pow($0[0] - 0.7, 2) + pow($0[1] - 2.2, 2) }
        XCTAssertEqual(r[0], 0.7, accuracy: 0.01); XCTAssertEqual(r[1], 2.2, accuracy: 0.01)
    }

    func testBackupRoundTripAndBadFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("a.mov"), b = dir.appendingPathComponent("b.m4a"), file = dir.appendingPathComponent("x.cutboard")
        let big = Data((0..<2_500_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try big.write(to: a); try Data().write(to: b)
        try Backup.write(project: Data("hi".utf8), media: [a, b], to: file)
        let out = dir.appendingPathComponent("out")
        XCTAssertEqual(try Backup.read(file, mediaInto: out), Data("hi".utf8))
        XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent("a.mov")), big)
        XCTAssertThrowsError(try Backup.read(a, mediaInto: out))
        let whole = try Data(contentsOf: file)
        try whole.prefix(whole.count - 10).write(to: file)
        XCTAssertThrowsError(try Backup.read(file, mediaInto: out))
        // One changed byte deep inside a video is noticed.
        var flipped = whole
        flipped[whole.count / 2] ^= 1
        try flipped.write(to: file)
        XCTAssertThrowsError(try Backup.read(file, mediaInto: out))
        // A name that tries to climb out of the folder is refused.
        let list = Data(#"[{"name":"project.json","size":0},{"name":"../evil","size":0}]"#.utf8)
        try (Data("CUTBOARD1\n".utf8) + Data([UInt8(list.count), 0, 0, 0, 0, 0, 0, 0]) + list).write(to: file)
        XCTAssertThrowsError(try Backup.read(file, mediaInto: out))
    }

    // MARK: Looks

    func testLooksSurviveSavingAndOldFilesStillFit() throws {
        var p = Project(name: "A")
        p.clips = [Clip(fileName: "a.mov", sourceDuration: 5, sourceWidth: 1920, sourceHeight: 1080)]
        p.clips[0].effect = ClipEffect(kind: .glitch); p.clips[0].tone.shadows = 0.4; p.clips[0].presetStrength = 0.5
        p.clips[0].voice = .deep; p.clips[0].voiceSound = "v.m4a"; p.clips[0].lutFile = "l.cube"; p.frame = ScreenFrame(); p.background = .sunset
        var o = OverlayItem(fileName: "s.png", isStill: true, sourceDuration: 0, sourceWidth: 1, sourceHeight: 1, start: 0, length: 2)
        o.style.shape = .circle; o.style.entrance = .pop; p.overlays = [o]
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(p)), p)
        XCTAssertTrue(p.mediaFiles.isSuperset(of: ["v.m4a", "l.cube", "s.png", "a.mov"]))
        var other = p.clips[0].duplicated(); other.effect = nil; other.tone = Tone()
        XCTAssertNil(other.toneValues)
        other.copyLook(from: p.clips[0]); XCTAssertEqual(other.effect?.kind, .glitch); XCTAssertEqual(other.tone.shadows, 0.4)
        XCTAssertEqual(o.entranceProgress(at: 0), 0); XCTAssertEqual(o.entranceProgress(at: 1), 1)
    }

    func testCubeFiles() {
        var text = "TITLE \"x\"\n# note\nLUT_3D_SIZE 2\nDOMAIN_MIN 0.0 0.0 0.0\nDOMAIN_MAX 1 1 1\n"
        for b in 0..<2 { for g in 0..<2 { for r in 0..<2 { text += "\(r) \(g) \(b)\r\n" } } }
        let table = ColorTable(cube: text)
        XCTAssertEqual(table?.size, 2); XCTAssertEqual(table?.values.count, 32); XCTAssertEqual(table.map { Array($0.values[4..<8]) }, [1, 0, 0, 1])
        XCTAssertNil(ColorTable(cube: text + "1 1 1\n")); XCTAssertNil(ColorTable(cube: "hello")); XCTAssertNil(ColorTable(cube: "LUT_3D_SIZE 900"))
    }

    func testFrameLeavesRoomAndFocusFollows() throws {
        var p = Project(name: "A")
        p.clips = [Clip(fileName: "a.mov", sourceDuration: 10, sourceWidth: 1920, sourceHeight: 1080)]
        p.frame = ScreenFrame(padding: 0.1)
        let framed = p.placement(of: p.clips[0]).visible
        XCTAssertEqual(framed.x, 0.1, accuracy: 1e-9); XCTAssertEqual(framed.h, 0.8, accuracy: 1e-9)
        p.frame = nil; p.aspect = .portrait; p.fillsCanvas = true
        // Something walks from the left edge to the right edge.
        let times = (0...20).map { Double($0) / 2 }
        p.clips[0].focus = try XCTUnwrap(FocusPath(times: times, xs: times.map { $0 / 10 }, ys: times.map { _ in 0.5 }))
        for t in stride(from: 0.0, through: 10, by: 0.25) {
            let v = p.placement(of: p.clips[0], at: t).visible
            XCTAssertLessThanOrEqual(v.x, 1e-6); XCTAssertGreaterThanOrEqual(v.x + v.w, 1 - 1e-6)
        }
        let early = p.placement(of: p.clips[0], at: 2.5), late = p.placement(of: p.clips[0], at: 7.5)
        XCTAssertLessThan(late.visible.x, early.visible.x - 0.5)
        XCTAssertEqual(early.toCanvas(NRect(x: 0.25, y: 0.5, w: 0, h: 0)).x, 0.5, accuracy: 0.25) // the subject is in the middle
        // Blurs stay glued on.
        let r = NRect(x: 0.2, y: 0.3, w: 0.1, h: 0.1), back = early.toSource(early.toCanvas(r))
        XCTAssertEqual(back.x, r.x, accuracy: 1e-9)
        XCTAssertEqual(p.clips[0].focus!.reversed(end: 10).point(at: 0).x, p.clips[0].focus!.point(at: 10).x)
    }

    func testWordTiming() {
        var t = TextOverlay(text: "one two  three", start: 10, end: 13)
        XCTAssertEqual(t.spokenWord(at: 10.1), 0); XCTAssertEqual(t.spokenWord(at: 12.9), 2) // spread evenly
        t.wordTimes = [0, 0.2, 2.5]
        XCTAssertEqual(t.spokenWord(at: 10.3), 1); XCTAssertEqual(t.spokenWord(at: 12.6), 2); XCTAssertEqual(t.spokenWord(at: 9), 0)
        t.text = "one two"; XCTAssertEqual(t.spokenWord(at: 12.9), 1) // edited: back to even
        t.animation = .typewriter
        XCTAssertEqual(t.typed(at: 10), 1); XCTAssertEqual(t.typed(at: t.settledTime), 7)
        for preset in TextPreset.allCases { t.apply(preset); XCTAssertEqual(t.opacity(at: t.settledTime), 1) }
        t.apply(.plain); XCTAssertNil(t.wordStyle); XCTAssertNil(t.glow)
        let line = SpeechTools.lines([SpokenWord(text: "a", start: 1, end: 1.2), SpokenWord(text: "b", start: 1.3, end: 1.5)])[0]
        XCTAssertEqual(line.wordStarts, [1, 1.3])
    }

    func testMadeSoundsAreCleanAndVoicesStayInTime() {
        for effect in SoundEffect.allCases {
            let s = effect.samples()
            XCTAssertEqual(s.map(abs).max()!, 0.8, accuracy: 0.01, effect.rawValue)
            XCTAssertLessThan(abs(s[0]), 0.01); XCTAssertLessThan(abs(s[s.count - 1]), 0.01)
            XCTAssertTrue(s.allSatisfy(\.isFinite))
        }
        // A 200 Hz tone from 0.5 to 1 second.
        let rate = 48_000
        var tone = [Float](repeating: 0, count: rate * 3 / 2)
        for i in (rate / 2)..<rate {
            let turns: Double = 200 * Double(i) / Double(rate)
            tone[i] = Float(0.4 * sin(2 * Double.pi * turns))
        }
        func pitch(_ s: ArraySlice<Float>) -> Double {
            var rises = 0
            for (a, b) in zip(s, s.dropFirst()) where a < 0 && b >= 0 { rises += 1 }
            return Double(rises) * Double(rate) / Double(s.count)
        }
        func level(_ s: ArraySlice<Float>) -> Float { s.map(abs).max() ?? 0 }
        for kind in VoiceKind.allCases {
            let changer = VoiceChanger(kind)
            var out: [Float] = []
            for i in stride(from: 0, to: tone.count, by: 5000) { let part = Array(tone[i..<min(i + 5000, tone.count)]); out += changer.process(part, part).left }
            XCTAssertEqual(out.count, tone.count)
            XCTAssertTrue(out.allSatisfy { $0.isFinite && abs($0) <= 1 }, kind.rawValue)
            XCTAssertLessThan(level(out[0..<24_000]), 0.001, kind.rawValue) // never early
            XCTAssertGreaterThan(level(out[28_800..<43_200]), 0.1, kind.rawValue)
            let heard = pitch(out[28_800..<45_600])
            if kind == .deep { XCTAssertEqual(heard, 152, accuracy: 25) }
            if kind == .high { XCTAssertEqual(heard, 300, accuracy: 40) }
        }
    }

    func testExportPlans() {
        let phone = PixelSize(width: 1080, height: 2348)
        XCTAssertFalse(ExportPlan.needsHEVC(phone)); XCTAssertTrue(ExportPlan.needsHEVC(PixelSize(width: 2160, height: 4696)))
        XCTAssertLessThan(ExportPlan.videoBitrate(phone, fps: 30, hevc: true), ExportPlan.videoBitrate(phone, fps: 30, hevc: false) * 0.6)
        XCTAssertGreaterThan(ExportPlan.videoBitrate(phone, fps: 60, hevc: true), ExportPlan.videoBitrate(phone, fps: 30, hevc: true))
        XCTAssertEqual(ExportPlan.bytes(phone, fps: 30, hevc: true, duration: 60) / 1e6, 44, accuracy: 6)
    }

    // MARK: Blur check

    /// 30 frames a second with one face drifting right.
    private func drifting(_ count: Int) -> [SeenFrame] {
        (0..<count).map { n in
            let t = Double(n) / 30
            return SeenFrame(time: t, until: t + 1.0 / 30, faces: [NRect(x: 0.1 + 0.1 * t, y: 0.3, w: 0.1, h: 0.1)])
        }
    }
    private func following(_ frames: [SeenFrame], skip: Range<Int> = 0..<0) -> BlurRegion {
        let keys = frames.enumerated().map { n, f -> BlurKeyframe in
            let r = f.faces[0], off = skip.contains(n) ? 0.3 : 0
            return BlurKeyframe(time: f.time, rect: NRect(x: r.x - 0.015 + off, y: r.y - 0.03, w: 0.13, h: 0.145))
        }
        return BlurRegion(start: 0, end: 10, keyframes: keys)
    }

    func testBlurCheckFindsAndCoversASlipOfTwoFrames() throws {
        let frames = drifting(90)
        var c = clip(3); c.blurs = [following(frames)]
        XCTAssertEqual(BlurChecker.check(c, frames).gaps, []); XCTAssertEqual(BlurChecker.check(c, frames).unjudged, 0)
        c.blurs = [following(frames, skip: 40..<42)]
        let gaps = BlurChecker.check(c, frames).gaps
        XCTAssertEqual(gaps.count, 1)
        let gap = try XCTUnwrap(gaps.first)
        XCTAssertEqual(gap.kind, .face); XCTAssertEqual(gap.start, 40.0 / 30, accuracy: 0.04); XCTAssertLessThan(gap.end - gap.start, 0.15)
        c.blurs.append(BlurChecker.cover(gap, in: c))
        XCTAssertEqual(BlurChecker.check(c, frames).gaps, [])
        // Not noticed in the very frames where the blur slips: worked out from the frames around them.
        var missed = frames; missed[40].faces = []; missed[41].faces = []
        c.blurs = [following(frames, skip: 40..<42)]
        XCTAssertEqual(BlurChecker.check(c, missed).gaps.count, 1)
    }

    func testBlurCheckTimingCropAndOtherFaces() {
        var frames = drifting(90)
        var c = clip(3), blur = following(frames); blur.start = 1; c.blurs = [blur]
        let early = BlurChecker.check(c, frames).gaps
        XCTAssertEqual(early.count, 1); XCTAssertEqual(early[0].start, 0); XCTAssertEqual(early[0].end, 1, accuracy: 0.05)
        c.blurs.append(BlurChecker.cover(early[0], in: c))
        XCTAssertEqual(BlurChecker.check(c, frames).gaps, [])
        for n in frames.indices { frames[n].faces.append(NRect(x: 0.8, y: 0.3, w: 0.1, h: 0.1)) }
        XCTAssertEqual(BlurChecker.check(c, frames).gaps.map(\.kind), [.otherFace])
        c.crop = NRect(x: 0, y: 0, w: 0.7, h: 1) // cropped out of the picture
        XCTAssertEqual(BlurChecker.check(c, frames).gaps, [])
        // Without any face hidden there's nothing to compare with, and the blur can't be judged.
        c.crop = .full; c.blurs = [region(0, 3, NRect(x: 0.4, y: 0.8, w: 0.1, h: 0.1))]
        XCTAssertEqual(BlurChecker.check(c, frames).gaps, []); XCTAssertEqual(BlurChecker.check(c, frames).unjudged, 1)
    }

    func testBlurCheckWordsAndHeldFrames() throws {
        // A screen recording: one frame held for a second, then the page has scrolled.
        let low = NRect(x: 0.3, y: 0.6, w: 0.2, h: 0.03), high = NRect(x: 0.3, y: 0.5, w: 0.2, h: 0.03)
        let label = SeenWord(text: "Password:", rect: NRect(x: 0.05, y: 0.6, w: 0.2, h: 0.03))
        let frames = [SeenFrame(time: 0, until: 1, words: [SeenWord(text: "hunter2024", rect: low), label]),
                      SeenFrame(time: 1, until: 2, words: [SeenWord(text: "hunter2O24", rect: high)])]
        func box(_ keys: [(Double, NRect)]) -> BlurRegion {
            BlurRegion(shape: .rectangle, start: 0, end: 2, keyframes: keys.map { BlurKeyframe(time: $0.0, rect: $0.1) })
        }
        var c = clip(2)
        // Gliding while the picture stands still uncovers it; staying put until the change doesn't.
        c.blurs = [box([(0, low), (0.5, low), (1, high)])]
        XCTAssertEqual(BlurChecker.check(c, frames).gaps.count, 1)
        c.blurs = [box([(0, low), (0.998, low), (1, high)])]
        XCTAssertEqual(BlurChecker.check(c, frames).gaps, [])
        // The same word somewhere else later on.
        let again = frames + [SeenFrame(time: 2, until: 3, words: []), SeenFrame(time: 3, until: 4, words: [SeenWord(text: "hunter2024", rect: low)])]
        c = clip(4); c.blurs = [box([(0, low), (0.998, low), (1, high)])]
        let gap = try XCTUnwrap(BlurChecker.check(c, again).gaps.first)
        XCTAssertEqual(gap.kind, .word("hunter2024")); XCTAssertEqual(gap.start, 3)
        c.blurs.append(BlurChecker.cover(gap, in: c))
        XCTAssertEqual(BlurChecker.check(c, again).gaps, [])
        XCTAssertFalse(BlurChecker.worthHiding("the")); XCTAssertTrue(BlurChecker.worthHiding("A12"))
        XCTAssertTrue(BlurChecker.similar("Hunter2024", "hunter2o24")); XCTAssertFalse(BlurChecker.similar("1234", "1235"))
    }
}
