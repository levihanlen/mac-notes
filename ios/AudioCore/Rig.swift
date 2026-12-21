import AVFAudio

/// A track as the engine plays it: a file laid on the memo's time.
struct Track: Identifiable, Equatable {
    var id: String
    var file: URL
    /// The memo time its first sample sounds at.
    var offset: Double = 0
    var gain: Float = 1
    var muted = false
    var solo = false
}

/// One AVAudioEngine, set up once for the earphones and microphone there are. When those
/// change it's thrown away and a new one made, which is simpler to trust than one that's
/// rewired. Tests run the same thing by hand, without any hardware.
final class Rig {
    enum Source {
        case microphone
        /// What it plays, straight back. For the simulator, whose microphone is the Mac's.
        case itself
        case nothing
    }

    typealias Heard = @Sendable (_ data: Data, _ frames: Int, _ time: Double, _ sample: Int64, _ peak: Float) -> Void

    private final class Player {
        let node = AVAudioPlayerNode()
        let file: AVAudioFile
        var track: Track
        var nextPass = 0
        /// What's left to queue of the pass it's in: where on the player's own count, where
        /// in the file, and how much.
        var part: (at: Int, from: Int, frames: Int)?
        var rate: Double { file.processingFormat.sampleRate }

        init(_ track: Track) throws {
            self.track = track
            file = try AVAudioFile(forReading: track.file)
        }
    }

    let engine: AVAudioEngine
    /// The microphone's format, when there is one.
    let reel: Tape.Reel?

    private let mixer = AVAudioMixerNode()
    private var players: [Player] = []
    private var run: Run?
    private let byHand: Bool
    private let hearsItself: Bool

    /// Queued ahead, so nothing stops when the app is slow to be asked for more.
    private static let ahead = 12.0
    /// Queued before it starts, which he waits for.
    private static let atOnce = 1.0

    /// `engine` is one already in manual rendering mode, or nil for the phone's own.
    init(source: Source, engine given: AVAudioEngine? = nil, silent: Bool = false, heard: @escaping Heard) throws {
        engine = given ?? AVAudioEngine()
        byHand = given != nil
        hearsItself = source == .itself
        engine.attach(mixer)
        // The rate it comes out at. Left alone a mixer takes 44.1 kHz, and everything would
        // be converted twice.
        let rate = byHand ? engine.manualRenderingFormat.sampleRate : engine.outputNode.outputFormat(forBus: 0).sampleRate
        guard rate > 0, let stereo = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2) else { throw Trouble.noOutput }
        try engine.connectNode(mixer, to: engine.mainMixerNode, format: stereo)
        if silent { engine.mainMixerNode.outputVolume = 0 }

        let tapped: AVAudioNode? = switch source {
        case .microphone: engine.inputNode
        case .itself: mixer
        case .nothing: nil
        }
        guard let tapped else { reel = nil; return }
        if source == .itself {
            // With no track in it the mixer isn't asked for anything, and hears nothing.
            let hush = AVAudioSourceNode { silent, _, _, buffers in
                for buffer in UnsafeMutableAudioBufferListPointer(buffers) { memset(buffer.mData, 0, Int(buffer.mDataByteSize)) }
                silent.pointee = true
                return noErr
            }
            engine.attach(hush)
            try engine.connectNode(hush, to: mixer, format: stereo)
        }

        // The microphone's own format: nothing is converted. Voice processing (which is
        // where echo cancellation lives) is off unless asked for, and it isn't.
        let format = tapped.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw Trouble.noMicrophone }
        reel = Tape.Reel(rate: format.sampleRate, channels: Int(format.channelCount))

        let byHand = byHand
        try tapped.installAudioTap(onBus: 0, bufferSize: AVAudioFrameCount(format.sampleRate / 10), format: format) { buffer, when in
            let time = byHand ? Double(when.sampleTime) / when.sampleRate : AVAudioTime.seconds(forHostTime: when.hostTime)
            let (data, peak) = Self.interleaved(buffer)
            heard(data, buffer.frameLength, time, when.sampleTime, peak)
        }
    }

    enum Trouble: Error { case noMicrophone, noOutput }

    func start() throws {
        engine.prepare()
        try engine.start()
    }

    func stop() {
        halt()
        engine.stop()
    }

    var isRunning: Bool { engine.isRunning }

    /// The clock, in seconds.
    var now: Double {
        byHand ? Double(engine.manualRenderingSampleTime) / engine.manualRenderingFormat.sampleRate
            : AVAudioTime.seconds(forHostTime: mach_absolute_time())
    }

    /// What it plays straight back never went through the air.
    var inputLatency: Double { hearsItself ? 0 : Session.inputLatency }
    var outputLatency: Double { hearsItself ? 0 : Session.outputLatency }

    // MARK: Tracks

    /// Puts in the tracks that are new and takes out the ones that are gone, with the engine
    /// (and so the microphone) running on. Not while a run is playing.
    func set(_ tracks: [Track]) throws {
        for player in players where !tracks.contains(where: { $0.id == player.track.id && $0.file == player.track.file }) {
            player.node.stop()
            engine.detach(player.node)
        }
        players = try tracks.map { track in
            if let old = players.first(where: { $0.track.id == track.id && $0.track.file == track.file }) {
                old.track = track
                return old
            }
            let player = try Player(track)
            engine.attach(player.node)
            try engine.connectNode(player.node, to: mixer, format: player.file.processingFormat)
            return player
        }
        balance(tracks)
    }

    /// Gain, mute and solo, which can change while it plays.
    func balance(_ tracks: [Track]) {
        let solo = tracks.contains(where: \.solo)
        for player in players {
            guard let track = tracks.first(where: { $0.id == player.track.id }) else { continue }
            player.node.volume = track.muted || (solo && !track.solo) ? 0 : track.gain
        }
    }

    // MARK: Playing

    /// Plays a run. All the tracks start on the same sample, at `run.start` on the clock,
    /// which has to be a little ahead of now.
    func play(_ run: Run) throws {
        self.run = run
        guard run.rolling else { return }
        for player in players {
            player.nextPass = 0
            player.part = nil
            try queue(player, run, through: Self.atOnce, pieces: .max)
        }
        for player in players {
            // By hand the count is the player's own, at its file's rate.
            let when = byHand
                ? AVAudioTime(sampleTime: AVAudioFramePosition((run.start * player.rate).rounded()), atRate: player.rate)
                : AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: run.start))
            try player.node.playAudio(at: when)
        }
    }

    /// Queues more. Called every so often while a run plays; a little at a time for each
    /// track, so a memo with many doesn't hold everything up.
    func feed() throws {
        guard let run, run.rolling else { return }
        for player in players { try queue(player, run, through: now - run.start + Self.ahead, pieces: 6) }
    }

    func halt() {
        run = nil
        for player in players { player.node.stop() }
    }

    /// When the tracks really started, by the engine's own count. The same as `run.start`
    /// unless the phone was too slow to have them ready.
    var began: Double? {
        guard let player = players.first, let node = player.node.lastRenderTime, node.isHostTimeValid,
              let time = player.node.playerTime(forNodeTime: node), time.sampleTime > 0 else { return nil }
        return AVAudioTime.seconds(forHostTime: node.hostTime) - Double(time.sampleTime) / time.sampleRate
    }

    /// Reads the file here rather than leaving it to the player, which reads on a thread of
    /// its own and plays silence until it has something.
    ///
    /// Each pass begins at the frame nearest its true time, counted from the run's start,
    /// so rounding never adds up and the tracks stay together however long it loops.
    private func queue(_ player: Player, _ run: Run, through horizon: Double, pieces: Int) throws {
        let rate = player.rate, format = player.file.processingFormat
        var pieces = pieces
        while pieces > 0 {
            if player.part == nil {
                guard let span = run.pass(player.nextPass), span.begins < horizon else { return }
                player.nextPass += 1
                player.part = Self.part(span, offset: player.track.offset, rate: rate, length: Int(player.file.length))
                continue
            }
            guard var part = player.part, Double(part.at) < horizon * rate else { return }
            let frames = min(part.frames, Int(rate / 2))
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return }
            player.file.framePosition = AVAudioFramePosition(part.from)
            try player.file.read(into: buffer, frameCount: AVAudioFrameCount(frames))
            guard buffer.frameLength > 0 else {
                player.part = nil
                continue
            }
            player.node.scheduleBuffer(buffer, at: AVAudioTime(sampleTime: AVAudioFramePosition(part.at), atRate: rate), options: [])
            let read = Int(buffer.frameLength)
            part = (part.at + read, part.from + read, part.frames - read)
            player.part = part.frames > 0 ? part : nil
            pieces -= 1
        }
    }

    /// The part of a track's file that sounds during a pass, if any does.
    private static func part(_ span: (begins: Double, ends: Double, time: Double), offset: Double, rate: Double, length: Int) -> (at: Int, from: Int, frames: Int)? {
        var at = Int((span.begins * rate).rounded())
        var from = Int(((span.time - offset) * rate).rounded())
        var frames = span.ends.isFinite ? Int((span.ends * rate).rounded()) - at : length - from
        if from < 0 {
            at -= from
            frames += from
            from = 0
        }
        frames = min(frames, length - from)
        return frames > 0 ? (at, from, frames) : nil
    }

    private static func interleaved(_ buffer: AVReadOnlyAudioPCMBuffer) -> (Data, Float) {
        let frames = buffer.frameLength
        var data = Data()
        var peak: Float = 0
        buffer.withUnsafeAudioBufferList { list in
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
            // One buffer a channel, or one with the channels side by side already.
            let channels = buffers.flatMap { buffer -> [(UnsafePointer<Float>, Int)] in
                guard let start = buffer.mData?.assumingMemoryBound(to: Float.self) else { return [] }
                let count = Int(buffer.mNumberChannels)
                return (0..<count).map { (UnsafePointer(start + $0), count) }
            }
            var samples = [Float](repeating: 0, count: frames * channels.count)
            for (index, (start, stride)) in channels.enumerated() {
                for frame in 0..<frames {
                    let sample = start[frame * stride]
                    samples[frame * channels.count + index] = sample
                    peak = max(peak, abs(sample))
                }
            }
            data = samples.withUnsafeBytes { Data($0) }
        }
        return (data, peak)
    }
}
