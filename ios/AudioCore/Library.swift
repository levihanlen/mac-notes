import AVFAudio

struct Take: Codable, Identifiable, Equatable {
    var id: String
    var file: String
    /// The memo time of its first sample, the latencies taken off.
    var start: Double
    var duration: Double
    var made: Date
    /// Which time round the loop, 0 for one that isn't from a loop or came before it.
    var pass: Int
    /// Sung while the memo was paused, so it lines up with nothing.
    var loose: Bool
    var route: String
    var latency: Double
    var drift: Double
    /// His own correction, in ms. More is later.
    var nudge: Double = 0
    var gain: Float = 1
    var muted = false
    var solo = false

    /// Where it sounds on the memo.
    var offset: Double { start + nudge / 1000 }
}

struct Memo: Codable, Identifiable, Equatable {
    var id: String
    var title: String
    var made: Date
    /// The file as it came, which nothing changes.
    var original: String
    /// The same without compression, so any place in it can be started from exactly.
    var playable: String
    var duration: Double
    var muted = false
    var solo = false
    var takes: [Take] = []
}

/// The memos on the phone: a folder each, with the file he brought in or sang, its takes,
/// and memo.json. In Documents, so the Files app shows them too.
struct Library {
    let root: URL

    static let originalTrack = "original"

    func folder(_ memo: String) -> URL { root.appending(path: memo) }

    func all() -> [Memo] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.compactMap(memo).sorted { $0.made > $1.made }
    }

    func memo(_ id: String) -> Memo? {
        guard let data = try? Data(contentsOf: folder(id).appending(path: "memo.json")) else { return nil }
        return try? JSONDecoder().decode(Memo.self, from: data)
    }

    func save(_ memo: Memo) throws {
        try make(folder(memo.id))
        try JSONEncoder().encode(memo).write(to: folder(memo.id).appending(path: "memo.json"), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func delete(_ id: String) { try? FileManager.default.removeItem(at: folder(id)) }

    func deleteTake(_ take: Take, of memo: inout Memo) throws {
        memo.takes.removeAll { $0.id == take.id }
        try save(memo)
        try? FileManager.default.removeItem(at: folder(memo.id).appending(path: take.file))
    }

    /// Copies an audio file in. Slow for a long one, so not on the main thread.
    func bringIn(_ url: URL, title: String? = nil) throws -> Memo {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        let id = UUID().uuidString
        let folder = folder(id)
        do {
            try make(folder)
            let original = "original." + (url.pathExtension.isEmpty ? "audio" : url.pathExtension.lowercased())
            try FileManager.default.copyItem(at: url, to: folder.appending(path: original))
            let duration = try unpack(folder.appending(path: original), to: folder.appending(path: "playable.caf"))
            let memo = Memo(id: id, title: title ?? url.deletingPathExtension().lastPathComponent, made: .now,
                            original: original, playable: "playable.caf", duration: duration)
            try save(memo)
            return memo
        } catch {
            delete(id)
            throw error
        }
    }

    /// Lists what a tape finished. Takes go to their memo; one with no memo yet becomes it.
    /// Returns the memos that changed and the ids of the takes.
    @discardableResult
    func add(_ recorded: [Tape.Recorded], nudge: (String) -> Double) throws -> [String] {
        var added: [String] = []
        for (id, parts) in Dictionary(grouping: recorded, by: { $0.run.memo }) {
            var parts = parts
            var memo: Memo
            if let old = self.memo(id) {
                memo = old
                parts.removeAll { $0.file.lastPathComponent == memo.original }
            } else {
                let first = parts.removeFirst()
                let file = first.file.lastPathComponent
                memo = Memo(id: id, title: "recording " + Self.stamp.string(from: .now), made: .now, original: file, playable: file, duration: length(first))
            }
            let muted = Timeline.muted(parts.map { $0.piece.start..<($0.piece.start + length($0)) })
            for (part, muted) in zip(parts, muted) {
                memo.takes.removeAll { $0.id == part.id }
                memo.takes.append(Take(
                    id: part.id, file: part.file.lastPathComponent, start: part.piece.start, duration: length(part), made: .now,
                    pass: part.piece.pass, loose: !part.run.rolling, route: part.run.route, latency: part.run.latency,
                    drift: part.piece.drift, nudge: nudge(part.run.route), muted: muted))
                added.append(part.id)
            }
            try save(memo)
        }
        return added
    }

    func tracks(_ memo: Memo) -> [Track] {
        let folder = folder(memo.id)
        return [Track(id: Self.originalTrack, file: folder.appending(path: memo.playable), muted: memo.muted, solo: memo.solo)]
            + memo.takes.map { Track(id: $0.id, file: folder.appending(path: $0.file), offset: $0.offset, gain: $0.gain, muted: $0.muted, solo: $0.solo) }
    }

    func make(_ folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: Tape.unlocked)
    }

    private func length(_ part: Tape.Recorded) -> Double { Double(part.piece.frames.count) / part.rate }

    private static let stamp: DateFormatter = {
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyy-MM-dd HH:mm"
        return stamp
    }()

    /// Lossless, at the file's own rate. Starting an MP3 in the middle can be out by a
    /// fraction of a second; this can't.
    private func unpack(_ from: URL, to: URL) throws -> Double {
        let source = try AVAudioFile(forReading: from)
        let format = source.processingFormat
        let copy = try AVAudioFile(forWriting: to, settings: [
            AVFormatIDKey: kAudioFormatAppleLossless, AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: format.channelCount, AVEncoderBitDepthHintKey: 24,
        ], commonFormat: format.commonFormat, interleaved: format.isInterleaved)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1 << 16) else { throw CocoaError(.fileReadUnknown) }
        var frames: AVAudioFramePosition = 0
        while source.framePosition < source.length {
            try source.read(into: buffer)
            guard buffer.frameLength > 0 else { break }
            try copy.write(from: buffer)
            frames += AVAudioFramePosition(buffer.frameLength)
        }
        copy.close()
        guard frames > 0 else { throw CocoaError(.fileReadCorruptFile) }
        return Double(frames) / format.sampleRate
    }
}
