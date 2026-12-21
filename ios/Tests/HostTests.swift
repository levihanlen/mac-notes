import AVFAudio
import XCTest
@testable import Note

/// The whole thing going in real time, on the simulator's own audio clock. It hears what
/// it plays, so a take has to come out where the memo is; nothing listens to the room and
/// nothing is heard in it.
@MainActor
final class HostTests: XCTestCase {
    private var host: AudioHost!
    private var made: [String] = []

    override func setUp() async throws {
        host = AudioHost()
        let url = FileManager.default.temporaryDirectory.appending(path: "clicks.wav")
        try TimingCheck.write(to: url)
        await host.bringIn(url)
        made = [try XCTUnwrap(host.memo).id]
    }

    override func tearDown() async throws {
        for id in made { await host.delete(id) }
    }

    private func wait(_ seconds: Double) async throws { try await Task.sleep(for: .seconds(seconds)) }

    private func lateness(_ take: Take) throws -> Double? {
        let sound = try TimingCheck.samples(of: host.library.folder(XCTUnwrap(host.memo).id).appending(path: take.file))
        return TimingCheck.lateness(of: sound.samples, rate: sound.rate, start: take.start)
    }

    func testKeepsWhatWasSungBeforeAndAfterThePress() async throws {
        await host.play()
        XCTAssertEqual(host.state, .listening, host.report)
        try await wait(2)
        await host.keep()
        XCTAssertEqual(host.state, .recording)
        try await wait(2.4)
        await host.stop()
        XCTAssertEqual(host.state, .idle)
        XCTAssertTrue(host.isListening, "the microphone stays on through a pause")

        let take = try XCTUnwrap(host.memo?.takes.first)
        XCTAssertEqual(host.memo?.takes.count, 1)
        XCTAssertEqual(take.start, 0, accuracy: 0.001)
        XCTAssertEqual(take.duration, 4.3, accuracy: 0.3)
        XCTAssertEqual(try XCTUnwrap(lateness(take)), 0, accuracy: 0.0005)
    }

    func testRecordingGoesOnThroughAPauseASeekAndTheEnd() async throws {
        await host.play()
        try await wait(1.6)
        await host.keep()
        host.pause()
        XCTAssertEqual(host.state, .recording)
        try await wait(1.5)
        await host.play(from: 3.5)
        try await wait(2.5)
        XCTAssertEqual(host.state, .recording, "past the end of the memo it's still recording")
        await host.stop()
        let takes = try XCTUnwrap(host.memo?.takes)
        XCTAssertEqual(takes.map(\.loose), [false, true, false])
        XCTAssertEqual(takes[2].start, 3.5, accuracy: 0.001)
        XCTAssertGreaterThan(takes[2].offset + takes[2].duration, 5)
        XCTAssertEqual(host.duration, takes[2].offset + takes[2].duration, accuracy: 0.001)
    }

    func testALoopSetToHereGoesRound() async throws {
        await host.play(from: 1)
        try await wait(1.3)
        host.setLoop(Loop(start: 1, end: host.position))
        try await wait(2.6)
        await host.keep()
        await host.stop()
        let takes = try XCTUnwrap(host.memo?.takes)
        XCTAssertGreaterThanOrEqual(takes.count, 3)
        XCTAssertTrue(takes.allSatisfy { abs($0.start - 1) < 0.001 }, "\(takes.map(\.start))")
        XCTAssertEqual(takes.filter { !$0.muted }.count, 1)
    }

    func testARecordingIsThereAfterACrash() async throws {
        await host.play()
        try await wait(1.5)
        await host.keep()
        try await wait(1)
        // The app opening again finds the tape as a crash would have left it.
        let again = AudioHost()
        try await wait(1)
        let take = try XCTUnwrap(again.memos.first { $0.id == made[0] }?.takes.first)
        XCTAssertGreaterThan(take.duration, 2)
        XCTAssertEqual(take.start, 0, accuracy: 0.001)
    }

    func testNothingKeptLeavesNothing() async throws {
        await host.play()
        try await wait(1)
        host.pause()
        XCTAssertEqual(host.memo?.takes.count, 0)
        await host.load(nil)
        let tapes = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "tapes")
        for folder in try FileManager.default.contentsOfDirectory(at: tapes, includingPropertiesForKeys: nil) {
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).allSatisfy { !$0.hasSuffix(".pcm") })
        }
    }

    func testACallInTheMiddleOfARecording() async throws {
        await host.play()
        try await wait(1.5)
        await host.keep()
        post(.began)
        XCTAssertFalse(host.isListening)
        XCTAssertNotNil(host.trouble)
        try await wait(0.5)
        post(.ended, resume: true)
        XCTAssertNil(host.trouble)
        XCTAssertEqual(host.state, .recording)
        XCTAssertTrue(host.rolling)
        try await wait(1.6)
        await host.stop()
        let takes = try XCTUnwrap(host.memo?.takes)
        XCTAssertEqual(takes.count, 2)
        XCTAssertGreaterThan(takes[1].start, 1.3)
    }

    func testRecordingWithNoMemoBecomesOne() async throws {
        await host.startRecording()
        XCTAssertEqual(host.state, .recording, host.report)
        try await wait(1.5)
        await host.stop()
        let memo = try XCTUnwrap(host.memo)
        made.append(memo.id)
        XCTAssertEqual(memo.duration, 1.5, accuracy: 0.4)
        XCTAssertTrue(memo.takes.isEmpty)
        await host.play()
        XCTAssertEqual(host.state, .listening)
    }

    private func post(_ type: AVAudioSession.InterruptionType, resume: Bool = false) {
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil, userInfo: [
            AVAudioSessionInterruptionTypeKey: type.rawValue,
            AVAudioSessionInterruptionOptionKey: resume ? AVAudioSession.InterruptionOptions.shouldResume.rawValue : 0,
        ])
    }
}
