import Foundation

// Where a recorded sample belongs in the memo. Pure sums, no audio: everything here is
// tested by itself (Tests/TimelineTests.swift).
//
// Two times are in play, both in seconds. The *clock* is the audio hardware's own: the
// phone's host time, or the frames rendered so far in a test. *Memo time* is the place in
// the memo. A Run ties one to the other.

struct Loop: Codable, Equatable {
    var start: Double
    var end: Double

    var length: Double { end - start }

    /// Shorter than this and the passes can't be queued up in time.
    static let shortest = 0.5
}

/// A stretch in which the memo played on without a jump, other than a loop going round. A
/// seek, a pause, a new loop or new earphones ends one and starts the next.
struct Run: Codable, Equatable {
    var id: Int
    /// Which of the tape's reels its samples are on (Tape.swift).
    var reel = 0
    /// The memo it's sung over.
    var memo: String
    /// The clock when the first sample left the engine.
    var start: Double
    /// The clock when it was stopped. Nil while it's going.
    var end: Double?
    /// The memo time it started from.
    var from: Double
    var loop: Loop?
    /// False when the memo wasn't playing: it was paused while recording went on, or
    /// there's no memo yet and he's singing one.
    var rolling = true
    /// From leaving the engine to reaching his ears, and from his mouth to the tap.
    var outputLatency: Double
    var inputLatency: Double
    /// The microphone and the earphones.
    var route: String

    /// The memo time of `elapsed` seconds in, and which pass of the loop that is.
    func memoTime(at elapsed: Double) -> (pass: Int, time: Double) {
        guard rolling else { return (0, from) }
        guard let loop, from < loop.end, from + elapsed >= loop.end else { return (0, from + elapsed) }

        let past = from + elapsed - loop.end
        let rounds = (past / loop.length).rounded(.down)
        return (Int(rounds) + 1, loop.start + past - rounds * loop.length)
    }

    /// When pass `pass` begins and ends, in seconds in, and the memo time it begins at.
    /// Without a loop there's one pass and it has no end.
    func pass(_ pass: Int) -> (begins: Double, ends: Double, time: Double)? {
        guard rolling, let loop, from < loop.end else { return pass == 0 ? (0, .infinity, from) : nil }

        let first = loop.end - from
        if pass == 0 { return (0, first, from) }
        return (first + Double(pass - 1) * loop.length, first + Double(pass) * loop.length, loop.start)
    }

    /// Between a sample leaving the engine and what he sang to it reaching the tap.
    var latency: Double { outputLatency + inputLatency }
}

/// Recorded frames that arrived together: `frames` of them from `frame` on, the first
/// taken at `time` on the clock.
struct Block: Codable, Equatable {
    var frame: Int
    var time: Double
    var frames: Int
    /// Whether it carries straight on from the block before, with no sample missing.
    var joined: Bool

    enum CodingKeys: String, CodingKey { case frame = "f", time = "t", frames = "n", joined = "j" }
}

/// A piece of a recording that lines up with the memo by one number.
struct Piece: Equatable {
    var run: Int
    var pass: Int
    var frames: Range<Int>
    /// The memo time of its first frame.
    var start: Double
    /// How far the clock had wandered from the sample count by its last frame, in seconds.
    var drift: Double
}

enum Timeline {
    /// Cuts what was recorded into pieces: one for each run and each pass of its loop.
    /// What's shorter than `shortest` is left out.
    static func pieces(runs: [Run], blocks: [Block], rate: Double, shortest: Double = 1) -> [Piece] {
        let stretches = joined(blocks)
        var pieces: [Piece] = []

        for run in runs {
            for stretch in stretches {
                // What he heard at the clock's `t` was sung back by `t + latency`.
                let zero = run.start + run.latency
                let opens = max(stretch.starts, zero) - zero
                let closes = min(stretch.ends(rate), (run.end ?? .infinity) + run.latency) - zero
                guard closes > opens else { continue }

                var pass = run.memoTime(at: opens).pass
                while let span = run.pass(pass), span.begins < closes {
                    let a = stretch.frame(at: zero + max(opens, span.begins), rate)
                    let b = stretch.frame(at: zero + min(closes, span.ends), rate)
                    if Double(b - a) >= shortest * rate {
                        // The true time of the frame it was rounded to.
                        let first = stretch.time(of: a, rate) - zero
                        let last = stretch.time(of: b, rate) - zero
                        pieces.append(Piece(
                            run: run.id, pass: pass, frames: a..<b,
                            start: run.rolling ? span.time + first - span.begins : run.from,
                            drift: last - first - Double(b - a) / rate))
                    }
                    pass += 1
                }
            }
        }
        return pieces
    }

    /// Of takes kept together, the ones to mute: where some cover the same part of the memo
    /// (the passes of a loop), only the longest sounds, or the last of those as long.
    static func muted(_ spans: [Range<Double>]) -> [Bool] {
        spans.indices.map { i in
            spans.indices.contains { j in
                guard i != j, spans[i].overlaps(spans[j]) else { return false }
                let shared = spans[i].clamped(to: spans[j])
                let shorter = min(length(spans[i]), length(spans[j]))
                // Two takes that only touch at the ends can both sound.
                guard length(shared) > shorter / 4 else { return false }
                let more = length(spans[j]) - length(spans[i])
                return abs(more) < 0.25 ? j > i : more > 0
            }
        }
    }

    private static func length(_ span: Range<Double>) -> Double { span.upperBound - span.lowerBound }

    private static func joined(_ blocks: [Block]) -> [Stretch] {
        var stretches: [Stretch] = []
        for block in blocks where block.frames > 0 {
            if block.joined, let last = stretches.last?.blocks.last, last.frame + last.frames == block.frame {
                stretches[stretches.count - 1].blocks.append(block)
            } else {
                stretches.append(Stretch(blocks: [block]))
            }
        }
        return stretches
    }
}

/// Blocks with no sample missing between them.
private struct Stretch {
    var blocks: [Block]

    var starts: Double { blocks[0].time }

    func ends(_ rate: Double) -> Double {
        let last = blocks[blocks.count - 1]
        return last.time + Double(last.frames) / rate
    }

    /// The frame taken at `time`, by the nearest block's own time.
    func frame(at time: Double, _ rate: Double) -> Int {
        let block = blocks[lastIndex { $0.time <= time }]
        let frame = block.frame + Int(((time - block.time) * rate).rounded())
        return min(max(frame, blocks[0].frame), blocks[blocks.count - 1].frame + blocks[blocks.count - 1].frames)
    }

    func time(of frame: Int, _ rate: Double) -> Double {
        let block = blocks[lastIndex { $0.frame <= frame }]
        return block.time + Double(frame - block.frame) / rate
    }

    private func lastIndex(where holds: (Block) -> Bool) -> Int {
        var low = 0, high = blocks.count
        while low < high {
            let middle = (low + high) / 2
            if holds(blocks[middle]) { low = middle + 1 } else { high = middle }
        }
        return max(0, low - 1)
    }
}
