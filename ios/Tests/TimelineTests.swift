import XCTest
@testable import Note

final class TimelineTests: XCTestCase {
    private let rate = 48000.0

    private func run(_ id: Int = 1, start: Double = 100, end: Double? = nil, from: Double = 0, loop: Loop? = nil, rolling: Bool = true, out: Double = 0, in: Double = 0) -> Run {
        Run(id: id, memo: "m", start: start, end: end, from: from, loop: loop, rolling: rolling, outputLatency: out, inputLatency: `in`, route: "test")
    }

    /// Blocks of a tenth of a second from `start`, like the tap's.
    private func blocks(from start: Double, seconds: Double, frame: Int = 0, wander: Double = 0) -> [Block] {
        (0..<Int((seconds * 10).rounded())).map { n in
            Block(frame: frame + n * 4800, time: start + Double(n) * 0.1 * (1 + wander), frames: 4800, joined: n > 0)
        }
    }

    func testMemoTimeWithoutALoop() {
        XCTAssertEqual(run(from: 12).memoTime(at: 3.5).time, 15.5, accuracy: 1e-9)
    }

    func testMemoTimeGoesRoundALoop() {
        let run = run(from: 9, loop: Loop(start: 8, end: 12))
        XCTAssertEqual(run.memoTime(at: 2.9).time, 11.9, accuracy: 1e-9)
        XCTAssertEqual(run.memoTime(at: 2.9).pass, 0)
        XCTAssertEqual(run.memoTime(at: 3).time, 8, accuracy: 1e-9)
        XCTAssertEqual(run.memoTime(at: 3).pass, 1)
        XCTAssertEqual(run.memoTime(at: 3 + 4 * 5 + 1).time, 9, accuracy: 1e-9)
        XCTAssertEqual(run.memoTime(at: 3 + 4 * 5 + 1).pass, 6)
    }

    func testPlayingFromPastTheLoopIgnoresIt() {
        let run = run(from: 20, loop: Loop(start: 8, end: 12))
        XCTAssertEqual(run.memoTime(at: 100).time, 120, accuracy: 1e-9)
        XCTAssertEqual(run.pass(0)?.ends, .infinity)
        XCTAssertNil(run.pass(1))
    }

    func testPlayingFromBeforeTheLoopRunsIntoIt() {
        let run = run(from: 2, loop: Loop(start: 8, end: 12))
        XCTAssertEqual(run.pass(0)?.ends, 10)
        XCTAssertEqual(run.pass(1)?.time, 8)
        XCTAssertEqual(run.pass(2)?.begins, 14)
    }

    func testLatencyComesOff() throws {
        // What's sung to the memo's 5.000 leaves the engine at 100 and is taped at 100.2.
        let pieces = Timeline.pieces(runs: [run(end: 103, from: 5, out: 0.15, in: 0.05)], blocks: blocks(from: 99, seconds: 6), rate: rate)
        let piece = try XCTUnwrap(pieces.first)
        XCTAssertEqual(pieces.count, 1)
        XCTAssertEqual(piece.frames, Int(1.2 * rate)..<Int(4.2 * rate))
        XCTAssertEqual(piece.start, 5, accuracy: 1e-6)
    }

    func testListeningThatBeganLateStartsLateInTheMemo() throws {
        let pieces = Timeline.pieces(runs: [run(end: 110, out: 0.1)], blocks: blocks(from: 104.1, seconds: 3), rate: rate)
        XCTAssertEqual(try XCTUnwrap(pieces.first).start, 4, accuracy: 1e-6)
    }

    func testSeekAndPauseMakeSeparatePieces() {
        let runs = [run(1, start: 100, end: 102, from: 0), run(2, start: 102.1, end: 104.1, from: 30), run(3, start: 110, end: 112, from: 32)]
        // Nothing is taped between 105 and 109, while it's paused.
        let blocks = blocks(from: 100, seconds: 5) + blocks(from: 109, seconds: 4, frame: 5 * 48000)
        let pieces = Timeline.pieces(runs: runs, blocks: blocks, rate: rate)
        XCTAssertEqual(pieces.map(\.run), [1, 2, 3])
        XCTAssertEqual(pieces[1].start, 30, accuracy: 1e-6)
        XCTAssertEqual(pieces[1].frames.lowerBound, Int(2.1 * rate))
        XCTAssertEqual(pieces[2].start, 32, accuracy: 1e-6)
        XCTAssertEqual(pieces[2].frames.lowerBound, Int(6 * rate))
    }

    func testEachPassOfALoopIsItsOwn() {
        let loop = Loop(start: 8, end: 10)
        let pieces = Timeline.pieces(runs: [run(end: 107.3, from: 9, loop: loop, out: 0.02)], blocks: blocks(from: 100, seconds: 8), rate: rate)
        // One second to the loop's end, three whole passes, and 0.3 s of one that's dropped.
        XCTAssertEqual(pieces.map(\.pass), [0, 1, 2, 3])
        XCTAssertEqual(pieces.map(\.frames.count), [48000, 96000, 96000, 96000])
        for (piece, start) in zip(pieces, [9.0, 8, 8, 8]) { XCTAssertEqual(piece.start, start, accuracy: 1e-6) }
        for (one, next) in zip(pieces, pieces.dropFirst()) { XCTAssertEqual(one.frames.upperBound, next.frames.lowerBound) }
    }

    func testAnOddLoopNeverDrifts() {
        let loop = Loop(start: 1.00001, end: 2.77778)
        let pieces = Timeline.pieces(runs: [run(end: 700, from: 1.5, loop: loop)], blocks: blocks(from: 100, seconds: 600), rate: rate)
        XCTAssertGreaterThan(pieces.count, 330)
        for piece in pieces.dropFirst() { XCTAssertEqual(piece.start, loop.start, accuracy: 0.6 / rate) }
    }

    func testAPauseWhileRecordingHasNoPlaceInTheMemo() throws {
        let pieces = Timeline.pieces(runs: [run(end: 103, from: 7, rolling: false)], blocks: blocks(from: 100, seconds: 3), rate: rate)
        XCTAssertEqual(try XCTUnwrap(pieces.first).start, 7)
    }

    func testDriftIsMeasured() throws {
        let pieces = Timeline.pieces(runs: [run(end: 160)], blocks: blocks(from: 100, seconds: 60, wander: 0.0001), rate: rate)
        XCTAssertEqual(try XCTUnwrap(pieces.first).drift, 0.006, accuracy: 0.0002)
    }

    func testOnlyTheLongestPassSounds() {
        XCTAssertEqual(Timeline.muted([5..<8, 0..<8, 0..<8, 0..<3]), [true, true, false, true])
        XCTAssertEqual(Timeline.muted([0..<8, 7.9..<16]), [false, false])
        XCTAssertEqual(Timeline.muted([0..<8, 20..<30]), [false, false])
    }

    func testTimingCheckFindsHowLate() throws {
        for (rate, late) in [(48000.0, 0.0123), (24000.0, -0.004), (48000.0, 0.21)] {
            var samples = (0..<Int(4.8 * rate)).map { Float(sin(Double($0) * 0.7) * 0.002) }
            for time in TimingCheck.clicks {
                let first = Int(((time + late - 0.1) * rate).rounded())
                for n in 0..<Int(240 * rate / 48000) where samples.indices.contains(first + n) { samples[first + n] += TimingCheck.click[n * Int(48000 / rate)] * 0.1 }
            }
            XCTAssertEqual(try XCTUnwrap(TimingCheck.lateness(of: samples, rate: rate, start: 0.1)), late, accuracy: 0.0001)
        }
        XCTAssertNil(TimingCheck.lateness(of: (0..<230_000).map { _ in Float.random(in: -0.1...0.1) }, rate: 48000, start: 0))
    }
}
