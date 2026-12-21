import Accelerate
import AVFAudio

/// Finds how far off a take is by playing clicks and listening for them. What the phone says
/// its latencies are isn't always the whole of it; this measures the rest.
enum TimingCheck {
    static let rate = 48000.0
    /// Unevenly spaced, so one can't be taken for its neighbour.
    static let clicks = [0.50, 1.21, 1.83, 2.66, 3.24, 4.05]
    static let length = 4.8

    /// Five ms sweeping down: easy to find again after a small speaker and a room.
    static let click: [Float] = (0..<240).map { n in
        let t = Double(n) / rate
        return Float(0.8 * sin(2 * .pi * (6000 * t - 400_000 * t * t)) * sin(.pi * Double(n) / 240))
    }

    static func write(to url: URL) throws {
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 24, AVLinearPCMIsFloatKey: false,
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(length * rate))!
        buffer.frameLength = buffer.frameCapacity
        let samples = buffer.floatChannelData![0]
        samples.update(repeating: 0, count: Int(buffer.frameLength))
        for time in clicks {
            for (n, sample) in click.enumerated() { samples[Int((time * rate).rounded()) + n] = sample }
        }
        try file.write(from: buffer)
        file.close()
    }

    /// How late the take is, in seconds, or nil when the clicks can't be made out.
    /// `start` is the memo time of its first sample.
    static func lateness(of samples: [Float], rate: Double, start: Double) -> Double? {
        // The click as it is at the take's own rate.
        let step = self.rate / rate
        let wanted = stride(from: 0.0, to: Double(click.count - 1), by: step).map { at -> Float in
            let n = Int(at)
            return click[n] + (click[n + 1] - click[n]) * Float(at - Double(n))
        }
        let reach = Int(0.3 * rate)
        var found: [Double] = []

        for time in clicks {
            let expected = Int(((time - start) * rate).rounded())
            let from = expected - reach, count = 2 * reach
            guard from >= 0, from + count + wanted.count <= samples.count else { continue }
            var match = [Float](repeating: 0, count: count)
            samples.withUnsafeBufferPointer { vDSP_conv($0.baseAddress! + from, 1, wanted, 1, &match, 1, vDSP_Length(count), vDSP_Length(wanted.count)) }
            var peak: Float = 0, at: vDSP_Length = 0, mean: Float = 0
            vDSP_maxmgvi(match, 1, &peak, &at, vDSP_Length(count))
            vDSP_meamgv(match, 1, &mean, vDSP_Length(count))
            guard peak > 1e-5, peak > 8 * mean else { continue }
            found.append((Double(from + Int(at)) / rate) + start - time)
        }
        guard found.count >= 3 else { return nil }
        let sorted = found.sorted()
        let middle = sorted[sorted.count / 2]
        // Most have to agree, or it heard something else.
        guard found.filter({ abs($0 - middle) < 0.003 }).count * 2 > clicks.count else { return nil }
        return middle
    }

    static func samples(of url: URL) throws -> (samples: [Float], rate: Double) {
        let file = try AVAudioFile(forReading: url)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: buffer)
        return (Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))), file.processingFormat.sampleRate)
    }
}
