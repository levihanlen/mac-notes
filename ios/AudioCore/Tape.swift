import AVFAudio

/// What the microphone hears, on the phone's disk. While nothing is kept it holds the last
/// ten minutes and throws the rest away; once kept it grows until `finish`.
///
/// A folder of short files of raw samples, each with a log of when its samples were taken,
/// and a journal of what was playing. Everything is written as it comes in, so after a
/// crash `recover` makes the same takes from what's there. A folder that was never kept is
/// deleted.
///
///     tape.jsonl      a line for each reel and run; the last line for a run counts
///     000012.pcm      five seconds of 32-bit samples
///     000012.jsonl    a line for each block of them
///     kept            there when he pressed keep
final class Tape: @unchecked Sendable {
    /// One microphone in one format. New earphones start a new reel.
    struct Reel: Codable, Equatable {
        var rate: Double
        var channels: Int
    }

    struct Recorded {
        var id: String
        var run: Run
        var piece: Piece
        var rate: Double
        var file: URL
    }

    private struct Chunk {
        var name: String
        var reel: Int
        var blocks: [Block] = []

        var first: Int { blocks.first?.frame ?? 0 }
        var frames: Int { blocks.reduce(0) { $0 + $1.frames } }
    }

    private struct Line: Codable {
        var reel: Reel?
        var run: Run?
    }

    private struct ChunkLine: Codable {
        var reel: Int?
        var block: Block?
    }

    let folder: URL
    /// Told once, when the phone won't take any more (its disk is full).
    var onFailure: ((Error) -> Void)?

    private let holds: Double
    private let queue = DispatchQueue(label: "tape", qos: .userInitiated)
    private var reels: [Reel] = []
    private var runs: [Run] = []
    private var chunks: [Chunk] = []
    private var made = 0
    private var isKept = false
    private var failed = false
    private var journal: FileHandle?
    private var samples: FileHandle?
    private var log: FileHandle?
    /// Where the reel's next sample would be, on the hardware's count, if none is missing.
    private var expected: Int64?
    private var skipped = true
    private var frame = 0
    private var newest = -Double.infinity

    private static let chunkSeconds = 5.0
    private static let longestGap = 2.0

    init(in root: URL, holds: Double = 600) throws {
        self.holds = holds
        folder = root.appending(path: UUID().uuidString)
        // Reachable while the phone is locked, which is when most of this happens.
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: Self.unlocked)
        journal = try Self.open(folder.appending(path: "tape.jsonl"))
    }

    // MARK: Writing

    /// Starts a reel for a microphone, and says which it is.
    func start(_ reel: Reel) -> Int {
        queue.sync {
            closeChunk()
            reels.append(reel)
            expected = nil
            skipped = true
            frame = 0
            attempt { try write(Line(reel: reel), to: journal) }
            return reels.count - 1
        }
    }

    /// Notes a run, or what has changed about it.
    func note(_ run: Run) {
        queue.sync {
            if let index = runs.lastIndex(where: { $0.id == run.id }) { runs[index] = run } else { runs.append(run) }
            attempt { try write(Line(run: run), to: journal) }
        }
    }

    /// Takes in what the tap heard. `sample` is the hardware's count, `time` the clock's.
    func add(_ data: Data, frames: Int, time: Double, sample: Int64) {
        queue.async { [self] in
            guard let reel = reels.last, frames > 0 else { return }
            newest = max(newest, time + Double(frames) / reel.rate)

            // Only what was sung to a run: while he's paused nothing is written.
            guard runs.suffix(4).contains(where: { run in
                run.reel == reels.count - 1 && newest > run.start + run.latency
                    && time < (run.end ?? .infinity) + run.latency
            }) else {
                skipped = true
                return
            }

            let missing = expected.map { sample - $0 } ?? 0
            var joined = !skipped && missing == 0
            attempt {
                // The phone was too busy for a moment. Silence keeps the rest in place.
                if !skipped, missing > 0, Double(missing) < Self.longestGap * reel.rate {
                    let gap = Block(frame: frame, time: time - Double(missing) / reel.rate, frames: Int(missing), joined: true)
                    try write(gap, Data(count: Int(missing) * reel.channels * 4))
                    joined = true
                }
                try write(Block(frame: frame, time: time, frames: frames, joined: joined), data)
            }
            skipped = false
            expected = sample + Int64(frames)
            if !isKept { forget() }
        }
    }

    private func write(_ block: Block, _ data: Data) throws {
        let reel = reels.count - 1
        if samples == nil || Double(chunks[chunks.count - 1].frames) >= Self.chunkSeconds * reels[reel].rate {
            closeChunk()
            let name = String(format: "%06d", made)
            made += 1
            samples = try Self.open(folder.appending(path: name + ".pcm"))
            log = try Self.open(folder.appending(path: name + ".jsonl"))
            chunks.append(Chunk(name: name, reel: reel))
            try write(ChunkLine(reel: reel), to: log)
        }
        try samples?.write(contentsOf: data)
        try write(ChunkLine(block: block), to: log)
        chunks[chunks.count - 1].blocks.append(block)
        frame += block.frames
    }

    /// Drops whole files from the front for as long as the rest is enough.
    private func forget() {
        var held = chunks.reduce(0) { $0 + seconds($1) }
        while chunks.count > 1, held - seconds(chunks[0]) >= holds {
            let old = chunks.removeFirst()
            held -= seconds(old)
            for end in [".pcm", ".jsonl"] { try? FileManager.default.removeItem(at: folder.appending(path: old.name + end)) }
        }
        guard let oldest = chunks.first?.blocks.first?.time else { return }
        runs.removeAll { run in run.end.map { $0 + run.latency < oldest } ?? false }
    }

    private func seconds(_ chunk: Chunk) -> Double { Double(chunk.frames) / reels[chunk.reel].rate }

    private func closeChunk() {
        // Onto the disk itself, so even a flat battery costs only the last file.
        try? samples?.synchronize()
        try? log?.synchronize()
        try? samples?.close()
        try? log?.close()
        samples = nil
        log = nil
    }

    private func attempt(_ work: () throws -> Void) {
        guard !failed else { return }
        do { try work() } catch {
            failed = true
            onFailure?(error)
        }
    }

    // MARK: Keeping

    /// From now on nothing is thrown away.
    func keep() {
        queue.sync {
            isKept = true
            attempt {
                try Data().write(to: folder.appending(path: "kept"))
                try journal?.synchronize()
            }
        }
    }

    /// How many seconds are held.
    var held: Double { queue.sync { chunks.reduce(0) { $0 + seconds($1) } } }

    /// The clock at the end of the newest sample that came in.
    var heardUntil: Double { queue.sync { newest } }

    /// Writes each piece as a file of its own, 24-bit, into `folder`. The tape stays until
    /// `discard`, so a crash before the takes are listed loses nothing.
    func finish(into destination: (Run) throws -> URL) throws -> [Recorded] {
        try queue.sync {
            closeChunk()
            var recorded: [Recorded] = []
            for (index, reel) in reels.enumerated() {
                let own = chunks.filter { $0.reel == index }
                let pieces = Timeline.pieces(runs: runs.filter { $0.reel == index }, blocks: own.flatMap(\.blocks), rate: reel.rate)
                for piece in pieces {
                    guard let run = runs.first(where: { $0.id == piece.run }) else { continue }
                    // The same name each time, so finishing twice doesn't make two.
                    let id = "\(folder.lastPathComponent.prefix(8).lowercased())-\(piece.run)-\(piece.pass)-\(piece.frames.lowerBound)"
                    let file = try destination(run).appending(path: id + ".wav")
                    try save(piece.frames, of: own, reel, to: file)
                    recorded.append(Recorded(id: id, run: run, piece: piece, rate: reel.rate, file: file))
                }
            }
            return recorded
        }
    }

    private func save(_ frames: Range<Int>, of chunks: [Chunk], _ reel: Reel, to url: URL) throws {
        try? FileManager.default.removeItem(at: url)
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: reel.rate, AVNumberOfChannelsKey: reel.channels,
            AVLinearPCMBitDepthKey: 24, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
        ], commonFormat: .pcmFormatFloat32, interleaved: true)
        let size = reel.channels * 4

        for chunk in chunks {
            let from = max(frames.lowerBound, chunk.first), to = min(frames.upperBound, chunk.first + chunk.frames)
            guard to > from else { continue }
            let data = try Data(contentsOf: folder.appending(path: chunk.name + ".pcm"))
            let start = (from - chunk.first) * size
            let there = min((to - from) * size, max(0, data.count - start))
            guard there > 0, let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(to - from)) else { continue }
            buffer.frameLength = AVAudioFrameCount(there / size)
            data.withUnsafeBytes { bytes in
                buffer.mutableAudioBufferList.pointee.mBuffers.mData!.copyMemory(from: bytes.baseAddress! + start, byteCount: there)
            }
            try file.write(from: buffer)
        }
        file.close()
    }

    func discard() {
        queue.sync {
            closeChunk()
            try? journal?.close()
            journal = nil
            failed = true
            chunks = []
            try? FileManager.default.removeItem(at: folder)
        }
    }

    // MARK: After a crash

    /// The tapes in `root` that were kept and never finished. The others are deleted.
    static func recover(in root: URL) -> [Tape] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return folders.compactMap { folder in
            if FileManager.default.fileExists(atPath: folder.appending(path: "kept").path) { return Tape(reading: folder) }
            try? FileManager.default.removeItem(at: folder)
            return nil
        }
    }

    private init(reading folder: URL) {
        self.folder = folder
        holds = .infinity
        isKept = true
        for line in Self.lines(Line.self, in: folder.appending(path: "tape.jsonl")) {
            if let reel = line.reel { reels.append(reel) }
            if let run = line.run {
                if let index = runs.firstIndex(where: { $0.id == run.id }) { runs[index] = run } else { runs.append(run) }
            }
        }
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { $0.hasSuffix(".pcm") }.map { String($0.dropLast(4)) }.sorted()
        for name in names {
            let lines = Self.lines(ChunkLine.self, in: folder.appending(path: name + ".jsonl"))
            guard let reel = lines.first?.reel, reels.indices.contains(reel) else { continue }
            chunks.append(Chunk(name: name, reel: reel, blocks: lines.compactMap(\.block)))
        }
        // One that was still going ended where the samples do. The one after it, if there
        // is one, started later.
        for index in runs.indices.dropLast() where runs[index].end == nil { runs[index].end = runs[index + 1].start }
    }

    // MARK: Files

    static let unlocked: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]

    private static func open(_ url: URL) throws -> FileHandle {
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: unlocked) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return try FileHandle(forWritingTo: url)
    }

    private func write(_ line: some Encodable, to file: FileHandle?) throws {
        try file?.write(contentsOf: JSONEncoder().encode(line) + Data([10]))
    }

    /// The last line may have been cut off by the crash; it's skipped.
    private static func lines<T: Decodable>(_ type: T.Type, in url: URL) -> [T] {
        ((try? Data(contentsOf: url)) ?? Data()).split(separator: 10).compactMap { try? JSONDecoder().decode(type, from: $0) }
    }
}
