import SwiftUI
import UniformTypeIdentifiers

/// Everything the sound can do, plainly, with a readout at the bottom.
struct SoundScreen: View {
    let host: AudioHost
    @State private var picks = false
    @State private var dragged: Double?
    @State private var loopStart: Double?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                memoRow
                if let trouble = host.trouble {
                    Text(trouble)
                        .font(.body.weight(.semibold))
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .overlay { RoundedRectangle(cornerRadius: 10).stroke(Ink.darkest, lineWidth: 2) }
                }
                if host.memo != nil {
                    scrubber
                    transport
                    loopRow
                }
                keepRow
                if let memo = host.memo { tracks(memo) }
                inputs
                timing
                readout
            }
            .padding(16)
        }
        .foregroundStyle(Ink.darkest)
        .background(.black)
        .disabled(host.checkingTiming)
        .fileImporter(isPresented: $picks, allowedContentTypes: [.audio]) { result in
            if case .success(let url) = result { Task { await host.bringIn(url) } }
        }
    }

    // MARK: Memo

    private var memoRow: some View {
        HStack(spacing: 12) {
            Menu {
                ForEach(host.memos) { memo in Button(memo.title) { Task { await host.load(memo.id) } } }
                if let memo = host.memo {
                    Divider()
                    Button("delete \(memo.title)", role: .destructive) { Task { await host.delete(memo.id) } }
                }
            } label: {
                Text(host.memo?.title ?? (host.memos.isEmpty ? "no memos yet" : "choose a memo"))
                    .font(.title3.weight(.semibold))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                    .contentShape(.rect)
            }
            .disabled(host.memos.isEmpty || host.recording)
            Button("bring in") { picks = true }.buttonStyle(Plain()).disabled(host.recording)
        }
    }

    // MARK: Playing

    private var scrubber: some View {
        VStack(spacing: 0) {
            Slider(value: Binding(get: { dragged ?? min(host.position, host.duration) }, set: { dragged = $0 }), in: 0...max(host.duration, 0.1)) { dragging in
                guard !dragging, let to = dragged else { return }
                host.seek(to)
                dragged = nil
            }
            .tint(Ink.dark)
            .accessibilityLabel("position")
            HStack {
                Text(clock(dragged ?? host.position))
                Spacer()
                Text(clock(host.duration))
            }
            .font(.footnote.monospacedDigit())
            .foregroundStyle(Ink.dark)
        }
    }

    private var transport: some View {
        HStack(spacing: 10) {
            Button("−15") { host.skip(-NowPlaying.skip) }.buttonStyle(Plain(wide: true))
            Button(host.rolling ? "pause" : "play") { Task { await host.toggle() } }.buttonStyle(Plain(wide: true, big: true))
            Button("+15") { host.skip(NowPlaying.skip) }.buttonStyle(Plain(wide: true))
        }
        .disabled(host.saving)
    }

    @ViewBuilder private var loopRow: some View {
        if let loop = host.loop {
            Button("loop \(clock(loop.start)) to \(clock(loop.end)): turn off") { host.setLoop(nil) }.buttonStyle(Plain(wide: true, filled: true))
        } else if let start = loopStart {
            HStack(spacing: 10) {
                Button("loop from \(clock(start)) to here") {
                    host.setLoop(Loop(start: start, end: host.position))
                    loopStart = nil
                }
                .buttonStyle(Plain(wide: true, filled: true))
                .disabled(host.position - start < Loop.shortest)
                Button("cancel") { loopStart = nil }.buttonStyle(Plain())
            }
        } else {
            Button("loop from here") { loopStart = host.position }.buttonStyle(Plain(wide: true))
        }
    }

    // MARK: Keeping

    @ViewBuilder private var keepRow: some View {
        if host.saving {
            Button("saving") {}.buttonStyle(Plain(wide: true, big: true)).disabled(true)
        } else if host.recording {
            VStack(alignment: .leading, spacing: 8) {
                Button("stop") { Task { await host.stop() } }.buttonStyle(Plain(wide: true, big: true, filled: true))
                HStack(spacing: 6) {
                    Text("recording")
                    if let since = host.recordingSince { Text(since, style: .timer).monospacedDigit() }
                    if !host.rolling, host.memo != nil { Text("(memo paused)") }
                }
                .font(.footnote)
            }
        } else if host.memo != nil {
            VStack(alignment: .leading, spacing: 8) {
                Button("keep") { Task { await host.keep() } }
                    .buttonStyle(Plain(wide: true, big: true, filled: true))
                    .disabled(host.held == 0 && host.state != .listening)
                Text(host.state == .listening ? "listening, \(clock(host.held)) held" : host.held > 0 ? "\(clock(host.held)) held" : "press play and it listens")
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(Ink.dark)
            }
        }
        if !host.recording, !host.saving, !host.rolling {
            Button("record without a memo") { Task { await host.startRecording() } }.buttonStyle(Plain(wide: true))
        }
    }

    // MARK: Tracks

    private func tracks(_ memo: Memo) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            row("original", under: clock(memo.duration), id: Library.originalTrack, muted: memo.muted, solo: memo.solo) { host.seek(0) }
            ForEach(Array(memo.takes.enumerated()), id: \.element.id) { index, take in
                VStack(alignment: .leading, spacing: 6) {
                    row("take \(index + 1)", under: describe(take), id: take.id, muted: take.muted, solo: take.solo) {
                        Task { await host.play(from: max(0, take.offset)) }
                    }
                    HStack(spacing: 6) {
                        ForEach([-10.0, -1, 1, 10], id: \.self) { step in
                            Button(step < 0 ? "−\(Int(-step))" : "+\(Int(step))") { host.setTrack(take.id) { $0.nudge += step } }
                                .buttonStyle(Plain(wide: true))
                                .accessibilityLabel("nudge \(step < 0 ? "earlier" : "later") by \(Int(abs(step))) ms")
                        }
                        Text(String(format: "%+.1f ms", take.nudge)).font(.footnote.monospacedDigit()).frame(width: 76, alignment: .trailing)
                        Menu("more") { Button("delete take \(index + 1)", role: .destructive) { host.deleteTake(take) } }
                            .font(.footnote)
                            .frame(minWidth: 44, minHeight: 44)
                    }
                }
            }
        }
        .disabled(host.recording || host.saving)
    }

    private func row(_ name: String, under: String, id: String, muted: Bool, solo: Bool, play: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Button(action: play) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).fontWeight(.semibold).strikethrough(muted)
                    Text(under).font(.footnote.monospacedDigit()).foregroundStyle(Ink.dark)
                }
                .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                .contentShape(.rect)
            }
            Button("solo") { host.setTrack(id) { $0.solo.toggle() } }.buttonStyle(Plain(filled: solo))
            Button("mute") { host.setTrack(id) { $0.muted.toggle() } }.buttonStyle(Plain(filled: muted))
        }
    }

    private func describe(_ take: Take) -> String {
        var parts = [take.loose ? "memo was paused" : "from \(clock(take.start))", "\(clock(take.duration)) long"]
        if take.pass > 0 { parts.append("pass \(take.pass + 1)") }
        if abs(take.drift) > 0.002 { parts.append(String(format: "drift %.1f ms", take.drift * 1000)) }
        return parts.joined(separator: ", ")
    }

    // MARK: Microphone and readout

    private var inputs: some View {
        HStack(spacing: 8) {
            ForEach(Microphone.allCases) { choice in
                Button(choice.name) { host.setInput(choice) }
                    .buttonStyle(Plain(wide: true, filled: host.microphone == choice))
                    .accessibilityAddTraits(host.microphone == choice ? .isSelected : [])
            }
        }
    }

    private var timing: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button("check timing (plays clicks)") { Task { await host.checkTiming() } }
                .buttonStyle(Plain(wide: true))
                .disabled(host.recording || host.saving)
            if let lateness = host.lateness { Text(lateness).font(.footnote) }
        }
    }

    private var readout: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            VStack(alignment: .leading, spacing: 10) {
                Text(host.report + String(format: "\nlevel %.3f, at %.2f s", host.level, host.position))
                Text(host.log.prefix(12).joined(separator: "\n"))
            }
            .font(.caption.monospaced())
            .foregroundStyle(Ink.dark)
            .textSelection(.enabled)
        }
    }
}

private func clock(_ seconds: Double) -> String {
    let tenths = Int((max(0, seconds) * 10).rounded())
    return String(format: "%d:%02d.%d", tenths / 600, tenths / 10 % 60, tenths % 10)
}

/// White on black with an edge, or black on white for what's on.
private struct Plain: ButtonStyle {
    var wide = false
    var big = false
    var filled = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(big ? .title2.weight(.semibold) : .body)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .padding(.horizontal, wide ? 6 : 14)
            .frame(maxWidth: wide ? .infinity : nil, minHeight: big ? 76 : 48)
            .foregroundStyle(filled ? .black : Ink.darkest)
            .background(filled ? Ink.darkest : .black, in: .rect(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).stroke(Ink.light) }
            .contentShape(.rect)
            .opacity(!enabled ? 0.4 : configuration.isPressed ? 0.6 : 1)
    }
}
