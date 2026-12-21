import AVFAudio
import XCTest
@testable import Note

/// The real engine, rendered by hand with no hardware: what it plays comes back at its
/// input some frames later, as it would through a room, and the takes have to be the memo
/// sample for sample.
final class RenderTests: XCTestCase {
    private var root: URL!
    private var library: Library!

    /// A mono track in the middle comes out of each side 3 dB down, as mixers have it.
    private static let side = Float(0.5).squareRoot()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        library = Library(root: root.appending(path: "memos"))
        try library.make(library.root)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    /// A room: an engine, its tape, and the delay between them.
    private final class Room {
        let rate = 48000.0
        let engine = AVAudioEngine()
        let tape: Tape
        var rig: Rig!
        private(set) var played: [Float] = []
        private let delay: Int
        private let output: AVAudioPCMBuffer
        private let input: AVAudioPCMBuffer
        private var runs = 0

        /// Of the delay, a third is getting out and the rest is getting in.
        init(delay: Int, in folder: URL) throws {
            self.delay = delay
            let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
            let stereo = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
            try engine.enableManualRenderingMode(.offline, format: stereo, maximumFrameCount: 512)
            output = AVAudioPCMBuffer(pcmFormat: stereo, frameCapacity: 512)!
            input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
            tape = try Tape(in: folder)
            let set = engine.inputNode.setManualRenderingInputPCMFormat(format) { [unowned self] frames in
                let samples = input.floatChannelData![0]
                for n in 0..<Int(frames) {
                    let at = played.count + n - self.delay
                    samples[n] = played.indices.contains(at) ? played[at] : 0
                }
                input.frameLength = frames
                return UnsafePointer(input.audioBufferList)
            }
            XCTAssertTrue(set)
            // By hand, the input is only asked for sound if something is plugged into it.
            let hush = AVAudioMixerNode()
            engine.attach(hush)
            try engine.connectNode(engine.inputNode, to: hush, format: format)
            try engine.connectNode(hush, to: engine.mainMixerNode, format: format)
            hush.outputVolume = 0
            let tape = tape
            rig = try Rig(source: .microphone, engine: engine) { data, frames, time, sample, _ in tape.add(data, frames: frames, time: time, sample: sample) }
            XCTAssertEqual(tape.start(try XCTUnwrap(rig.reel)), 0)
            try rig.start()
        }

        func play(_ memo: String, from: Double, loop: Loop? = nil, lead: Double = 0.05) throws -> Run {
            runs += 1
            let run = Run(id: runs, memo: memo, start: rig.now + lead, from: from, loop: loop,
                          outputLatency: Double(delay / 3) / rate, inputLatency: Double(delay - delay / 3) / rate, route: "room")
            tape.note(run)
            try rig.play(run)
            return run
        }

        func end(_ run: Run) {
            var run = run
            run.end = rig.now
            tape.note(run)
            rig.halt()
        }

        func render(_ seconds: Double) throws {
            var left = Int(seconds * rate)
            while left > 0 {
                let frames = min(512, left)
                XCTAssertEqual(try engine.renderOffline(AVAudioFrameCount(frames), to: output), .success)
                played += UnsafeBufferPointer(start: output.floatChannelData![0], count: frames)
                left -= frames
                try rig.feed()
            }
        }
    }

    /// Noise under clicks, so that one sample out is as wrong as a thousand.
    private func memo(seconds: Double, rate: Double = 48000) throws -> (Memo, [Float]) {
        var seed: UInt32 = 7
        var samples = (0..<Int(seconds * rate)).map { _ -> Float in
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return (Float(seed >> 8) / Float(1 << 24) - 0.5) * 0.3
        }
        for start in stride(from: 0, to: samples.count - 100, by: Int(rate / 2)) { for n in 0..<100 { samples[start + n] = n % 2 == 0 ? 0.8 : -0.8 } }
        let url = root.appending(path: "clicks.wav")
        try write(samples, rate: rate, to: url)
        return (try library.bringIn(url), try TimingCheck.samples(of: url).samples)
    }

    private func write(_ samples: [Float], rate: Double, to url: URL) throws {
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 24, AVLinearPCMIsFloatKey: false,
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = buffer.frameCapacity
        for (n, sample) in samples.enumerated() { buffer.floatChannelData![0][n] = sample }
        try file.write(from: buffer)
        file.close()
    }

    private func keep(_ room: Room, _ memo: Memo) throws -> [Take] {
        room.tape.keep()
        let recorded = try room.tape.finish { library.folder($0.memo) }
        try library.add(recorded, nudge: { _ in 0 })
        return try XCTUnwrap(library.memo(memo.id)).takes
    }

    private func sound(_ take: Take, _ memo: Memo) throws -> [Float] {
        try TimingCheck.samples(of: library.folder(memo.id).appending(path: take.file)).samples
    }

    private func assertSame(_ take: Take, _ memo: Memo, _ original: [Float], file: StaticString = #filePath, line: UInt = #line) throws {
        let samples = try sound(take, memo)
        let first = Int((take.start * 48000).rounded())
        XCTAssertEqual(take.start * 48000, Double(first), accuracy: 0.01, file: file, line: line)
        let there = original[first..<min(original.count, first + samples.count)].map { $0 * Self.side }
        assertSame(Array(samples.prefix(there.count)), there, "take from \(take.start)", file: file, line: line)
    }

    /// The largest difference anywhere, and if there is one, the shift that would mend it.
    private func assertSame(_ samples: [Float], _ wanted: [Float], within: Float = 1e-5, _ said: String, file: StaticString = #filePath, line: UInt = #line) {
        func worst(_ shift: Int) -> Float {
            samples.indices.reduce(0) { wanted.indices.contains($1 + shift) ? max($0, abs(samples[$1] - wanted[$1 + shift])) : $0 }
        }
        XCTAssertEqual(samples.count, wanted.count, file: file, line: line)
        guard worst(0) > within else { return }
        let bad = samples.indices.filter { abs(samples[$0] - wanted[$0]) > within }
        let best = (-60...60).min { worst($0) < worst($1) }!
        XCTFail("\(said): out by \(worst(0)); shifted \(best) samples it's out by \(worst(best)); \(bad.count) wrong of \(samples.count), from \(bad[0]) to \(bad[bad.count - 1])", file: file, line: line)
    }

    func testATakeLinesUpToTheSample() throws {
        let (memo, original) = try memo(seconds: 12)
        let room = try Room(delay: 9013, in: root)
        try room.rig.set(library.tracks(memo))

        // Plays 3 s, seeks, plays 2 s, pauses for 1 s, plays on.
        let one = try room.play(memo.id, from: 0)
        try room.render(3)
        room.end(one)
        let two = try room.play(memo.id, from: 7.25)
        try room.render(2)
        room.end(two)
        try room.render(1)
        let three = try room.play(memo.id, from: 1.5)
        try room.render(2)
        room.end(three)
        try room.render(0.5)

        let takes = try keep(room, memo)
        XCTAssertEqual(takes.map { ($0.start * 48000).rounded() }, [0, 7.25 * 48000, 1.5 * 48000])
        for take in takes {
            XCTAssertGreaterThan(take.duration, 1.9)
            try assertSame(take, memo, original)
        }
    }

    func testEveryPassOfALoopLinesUp() throws {
        let (memo, original) = try memo(seconds: 6)
        let room = try Room(delay: 2400, in: root)
        try room.rig.set(library.tracks(memo))
        let loop = Loop(start: 1.25, end: 2.75)
        let run = try room.play(memo.id, from: 0.5, loop: loop)
        try room.render(0.05 + 2.25 + 1.5 * 9)
        room.end(run)
        try room.render(0.2)

        let takes = try keep(room, memo)
        XCTAssertEqual(takes.map(\.pass), Array(0...9))
        for take in takes { try assertSame(take, memo, original) }
        XCTAssertEqual(takes.filter { !$0.muted }.map(\.pass), [0], "the way into the loop is the longest")
    }

    func testTracksPlayTogetherAndTakesPlayBackInPlace() throws {
        let (memo, original) = try memo(seconds: 6)
        let room = try Room(delay: 3000, in: root)
        try room.rig.set(library.tracks(memo))
        let run = try room.play(memo.id, from: 1)
        try room.render(3)
        room.end(run)
        try room.render(0.2)
        let take = try XCTUnwrap(keep(room, memo).first)

        // Muting the original leaves the take alone, in the original's place.
        var listed = try XCTUnwrap(library.memo(memo.id))
        listed.muted = true
        try room.rig.set(library.tracks(listed))
        try room.render(0.3)
        let from = room.played.count
        _ = try room.play(memo.id, from: 0.5, lead: 0.1)
        try room.render(2.5)
        let start = from + 4800
        // A mute fades over some 14 ms rather than clicking.
        assertSame(Array(room.played[start + 1000..<start + 24000]), [Float](repeating: 0, count: 23000), "before the take")
        assertSame(Array(room.played[start + 24000..<start + 110_000]), original[48000..<134_000].map { $0 / 2 }, "the take alone")

        // Both together are twice as loud, which they'd only be on the same sample.
        room.rig.halt()
        listed.muted = false
        try room.rig.set(library.tracks(listed))
        try room.render(0.3)
        let again = room.played.count + 4800
        _ = try room.play(memo.id, from: 2, lead: 0.1)
        try room.render(1)
        assertSame(Array(room.played[again + 1000..<again + 40_000]), original[97_000..<136_000].map { $0 * (Self.side + 0.5) }, within: 1e-4, "both")
        XCTAssertFalse(take.loose)
    }

    /// A bounce at CD rate goes through a converter, which may cost a few samples, not more.
    func testAMemoAtAnotherRate() throws {
        let (memo, _) = try memo(seconds: 5, rate: 44100)
        let clicks = root.appending(path: "check.wav")
        try TimingCheck.write(to: clicks)
        XCTAssertEqual(memo.duration, 5, accuracy: 1e-6)
        let source = try TimingCheck.samples(of: clicks).samples
        // The same clicks at 44.1 kHz.
        let slower = (0..<Int(4.7 * 44100)).map { n -> Float in
            let at = Double(n) * 48000 / 44100
            let whole = Int(at)
            return source[whole] + (source[whole + 1] - source[whole]) * Float(at - Double(whole))
        }
        let url = root.appending(path: "cd.wav")
        try write(slower, rate: 44100, to: url)
        let bounce = try library.bringIn(url)
        let room = try Room(delay: 4000, in: root)
        try room.rig.set(library.tracks(bounce))
        let run = try room.play(bounce.id, from: 0)
        try room.render(4.7)
        room.end(run)
        try room.render(0.2)
        let take = try XCTUnwrap(keep(room, bounce).first)
        let late = try XCTUnwrap(TimingCheck.lateness(of: sound(take, bounce), rate: 48000, start: take.start))
        XCTAssertEqual(late, 0, accuracy: 0.0005, "\(take.start) \(take.duration)")
    }

    func testTheMicrophoneIsNotTouched() throws {
        let room = try Room(delay: 1000, in: root)
        XCTAssertTrue(room.engine.isInManualRenderingMode)
        XCTAssertFalse(room.engine.inputNode.isVoiceProcessingEnabled)
    }
}
