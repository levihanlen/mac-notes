import XCTest
@testable import Note

final class TapeTests: XCTestCase {
    private var root: URL!
    private let rate = 8000.0

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func run(_ id: Int = 1, reel: Int = 0, start: Double = 0, end: Double? = nil, from: Double = 0) -> Run {
        Run(id: id, reel: reel, memo: "m", start: start, end: end, from: from, outputLatency: 0, inputLatency: 0, route: "test")
    }

    /// Half-second blocks whose samples count up, so a missing or doubled one shows.
    private func feed(_ tape: Tape, seconds: Range<Double>, skipping: Range<Double>? = nil) {
        for n in Int(seconds.lowerBound * 2)..<Int(seconds.upperBound * 2) {
            let time = Double(n) / 2
            if let skipping, skipping.contains(time) { continue }
            let first = Int(time * rate)
            let samples = (0..<Int(rate / 2)).map { value(first + $0) }
            tape.add(samples.withUnsafeBytes { Data($0) }, frames: samples.count, time: time, sample: Int64(first))
        }
    }

    private func value(_ frame: Int) -> Float { Float(frame % 4096) / 8192 }

    private func finish(_ tape: Tape) throws -> [(Tape.Recorded, [Float])] {
        try tape.finish { _ in root }.map { ($0, try TimingCheck.samples(of: $0.file).samples) }
    }

    func testHoldsOnlyTheLastTenMinutes() throws {
        let tape = try Tape(in: root)
        _ = tape.start(.init(rate: rate, channels: 1))
        tape.note(run())
        feed(tape, seconds: 0..<900)
        XCTAssertEqual(tape.held, 600, accuracy: 6)
        let files = try FileManager.default.contentsOfDirectory(atPath: tape.folder.path).filter { $0.hasSuffix(".pcm") }
        XCTAssertLessThanOrEqual(files.count, 122)

        tape.keep()
        feed(tape, seconds: 900..<960)
        tape.note(run(end: 960))
        let (recorded, samples) = try XCTUnwrap(finish(tape).first)
        XCTAssertEqual(Double(samples.count) / rate, 660, accuracy: 6)
        // The oldest sample left still knows its place.
        let first = Int((recorded.piece.start * rate).rounded())
        XCTAssertEqual(first + samples.count, Int(960 * rate))
        for n in stride(from: 0, to: samples.count, by: 997) { XCTAssertEqual(samples[n], value(first + n), accuracy: 1e-6) }
        tape.discard()
        XCTAssertFalse(FileManager.default.fileExists(atPath: tape.folder.path))
    }

    func testWritesNothingWhilePaused() throws {
        let tape = try Tape(in: root)
        _ = tape.start(.init(rate: rate, channels: 1))
        tape.note(run(start: 0, end: 3))
        feed(tape, seconds: 0..<10)
        XCTAssertEqual(tape.held, 3, accuracy: 0.01)
        tape.note(run(2, start: 10, from: 50))
        feed(tape, seconds: 10..<12)
        let takes = try finish(tape)
        XCTAssertEqual(takes.map(\.0.piece.start), [0, 50])
        XCTAssertEqual(takes[1].1[0], value(Int(10 * rate)), accuracy: 1e-6)
    }

    func testAMomentTooBusyIsSilenceAndTheRestStaysInPlace() throws {
        let tape = try Tape(in: root)
        _ = tape.start(.init(rate: rate, channels: 1))
        tape.note(run(end: 10))
        feed(tape, seconds: 0..<10, skipping: 4..<5)
        let takes = try finish(tape)
        XCTAssertEqual(takes.count, 1)
        XCTAssertEqual(takes[0].1[Int(4.5 * rate)], 0)
        XCTAssertEqual(takes[0].1[Int(7 * rate) + 5], value(Int(7 * rate) + 5), accuracy: 1e-6)
    }

    func testNewEarphonesInTheMiddle() throws {
        let tape = try Tape(in: root)
        _ = tape.start(.init(rate: rate, channels: 1))
        tape.note(run(end: 3))
        feed(tape, seconds: 0..<3)
        XCTAssertEqual(tape.start(.init(rate: rate, channels: 2)), 1)
        tape.note(run(2, reel: 1, start: 3, end: 5, from: 3))
        tape.add(Data(count: Int(2 * rate) * 8), frames: Int(2 * rate), time: 3, sample: 0)
        let takes = try finish(tape)
        XCTAssertEqual(takes.map(\.0.piece.start), [0, 3])
    }

    func testACrashLosesOnlyWhatWasNotKept() throws {
        let kept = try Tape(in: root)
        _ = kept.start(.init(rate: rate, channels: 1))
        kept.note(run(from: 20))
        feed(kept, seconds: 0..<7)
        kept.keep()
        feed(kept, seconds: 7..<12)
        XCTAssertEqual(kept.held, 12, accuracy: 0.01)
        let loose = try Tape(in: root)
        _ = loose.start(.init(rate: rate, channels: 1))
        loose.note(run())
        feed(loose, seconds: 0..<5)
        XCTAssertEqual(loose.held, 5, accuracy: 0.01)

        // Killed here, in the middle of writing a line.
        let last = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: kept.folder.path).filter { $0.hasSuffix(".jsonl") && $0 != "tape.jsonl" }.sorted().last)
        let handle = try FileHandle(forWritingTo: kept.folder.appending(path: last))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"block":{"f":960"#.utf8))
        try handle.close()

        let found = Tape.recover(in: root)
        XCTAssertEqual(found.map(\.folder.lastPathComponent), [kept.folder.lastPathComponent])
        XCTAssertFalse(FileManager.default.fileExists(atPath: loose.folder.path))
        let (recorded, samples) = try XCTUnwrap(finish(found[0]).first)
        XCTAssertEqual(recorded.piece.start, 20, accuracy: 1e-6)
        XCTAssertEqual(samples.count, Int(12 * rate))
        for n in stride(from: 0, to: samples.count, by: 97) { XCTAssertEqual(samples[n], value(n), accuracy: 1e-6) }
    }
}
