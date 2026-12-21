import AVFAudio
import UIKit

/// The sound: plays a memo and its takes, listens while they play, and keeps what was sung.
/// This is the native side of the AudioHost the /note page will talk to, so its verbs are
/// the page's. Everything here runs on the main thread; only the tape doesn't.
///
/// - The engine and the microphone stay on through a pause, since iOS won't let a locked
///   phone turn the microphone on again.
/// - Playing is a chain of runs (Timeline.swift). Whatever makes the memo jump ends one
///   and starts the next.
@MainActor @Observable
final class AudioHost {
    enum State: String { case idle, playing, listening, recording, saving }

    private(set) var memo: Memo?
    private(set) var memos: [Memo] = []
    private(set) var rolling = false
    private(set) var recording = false
    private(set) var saving = false
    private(set) var loop: Loop?
    private(set) var microphone: Microphone
    /// Why it isn't listening, in words for him. Nil when nothing's wrong.
    private(set) var trouble: String?
    /// The loudest the microphone has heard in the last moment, 0 to 1.
    private(set) var level: Float = 0
    /// When recording began, held audio included.
    private(set) var recordingSince: Date?
    /// The last few things that happened, newest first, for the test screen.
    private(set) var log: [String] = []
    private(set) var position = 0.0
    private(set) var held = 0.0
    /// What the last timing check found, in ms.
    private(set) var lateness: String?
    private(set) var checkingTiming = false

    /// Told after anything the lock screen shows has changed.
    @ObservationIgnored var onChange: (() -> Void)?

    let library: Library
    @ObservationIgnored private let tapes: URL
    @ObservationIgnored private var tape: Tape?
    @ObservationIgnored private var rig: Rig?
    @ObservationIgnored private var reel: Int?
    @ObservationIgnored private var run: Run?
    @ObservationIgnored private var runs = 0
    @ObservationIgnored private var checked = false
    @ObservationIgnored private var pass = 0
    /// Where the memo stands when no run is playing.
    @ObservationIgnored private var rest = 0.0
    @ObservationIgnored private var rigInput: String?
    @ObservationIgnored private var rigOutput: String?
    @ObservationIgnored private var interrupted = false
    @ObservationIgnored private var resumeAfter = false
    @ObservationIgnored private var restart: Task<Void, Never>?
    @ObservationIgnored private var pausedSince: Date?
    @ObservationIgnored private var ticker: Timer?
    @ObservationIgnored private let ear = Ear()

    /// How long the microphone waits on a paused memo before it's let go.
    private static let patience = 600.0
    /// From asking the engine to play to the first sample, so every track is ready.
    private static let lead = 0.1

    var state: State {
        if saving { return .saving }
        if recording { return .recording }
        return rolling ? (isListening ? .listening : .playing) : .idle
    }

    /// Whether the microphone is on. Paused, it hears but nothing is written.
    var isListening: Bool { reel != nil && rig?.isRunning == true && !interrupted }

    var duration: Double {
        guard let memo else { return 0 }
        return memo.takes.reduce(memo.duration) { max($0, $1.offset + $1.duration) }
    }

    init() {
        let files = FileManager.default
        library = Library(root: files.urls(for: .documentDirectory, in: .userDomainMask)[0].appending(path: "memos"))
        tapes = files.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "tapes")
        microphone = UserDefaults.standard.string(forKey: "microphone").flatMap(Microphone.init) ?? .wired

        try? library.make(library.root)
        try? library.make(tapes)
        var unsaved = tapes
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? unsaved.setResourceValues(values)

        let found = Tape.recover(in: tapes)
        memos = library.all()
        Task {
            for tape in found { await finish(tape, "found a recording from before the app stopped") }
            if !found.isEmpty { memos = library.all() }
        }
        watch()
    }

    // MARK: The memo

    func load(_ id: String?) async {
        if recording { await stop() }
        guard !saving else { return }
        endRun()
        loop = nil
        rest = 0
        position = 0
        memo = id.flatMap(library.memo)
        discardTape()
        setTracks()
        changed()
    }

    func bringIn(_ url: URL) async {
        note("bringing in \(url.lastPathComponent)")
        do {
            let library = library
            let memo = try await Task.detached { try library.bringIn(url) }.value
            memos = library.all()
            await load(memo.id)
        } catch {
            note("couldn't bring it in: \(error.localizedDescription)")
        }
    }

    func delete(_ id: String) async {
        if memo?.id == id { await load(nil) }
        library.delete(id)
        memos = library.all()
    }

    // MARK: Playing

    func play(from time: Double? = nil) async {
        guard memo != nil, !saving else { return }
        await askForMicrophone()
        // Finding the microphone allowed takes a moment, and he may have pressed again.
        guard memo != nil, !saving else { return }
        if let time { rest = clamped(time) } else if rolling { return }
        if rest >= duration - 0.05 { rest = 0 }
        if rolling { endRun(at: rest) }
        // A call may have ended without a word from iOS.
        interrupted = false
        guard ready() else { return }
        beginRun(rolling: true)
    }

    func pause() {
        guard rolling else { return }
        endRun()
        pausedSince = .now
        // He's still singing: it goes on, without a place in the memo.
        if recording { beginRun(rolling: false) }
        changed()
    }

    func toggle() async { if rolling { pause() } else { await play() } }

    func seek(_ time: Double) {
        let playing = rolling
        if playing { endRun() }
        rest = clamped(time)
        position = rest
        if playing { beginRun(rolling: true) } else { changed() }
    }

    func skip(_ seconds: Double) { seek(now + seconds) }

    func setLoop(_ wanted: Loop?) {
        var wanted = wanted
        if let asked = wanted, asked.length < Loop.shortest || asked.start < 0 || asked.end > duration { wanted = nil }
        let playing = rolling
        if playing { endRun() }
        loop = wanted
        // "To here" ends it where he already is: he means round again.
        if let wanted, rest >= wanted.end - 0.01 { rest = wanted.start }
        if playing { beginRun(rolling: true) } else { changed() }
    }

    // MARK: Takes

    /// Gain, mute, solo or nudge of a take. The original has only mute and solo.
    func setTrack(_ id: String, _ change: (inout Take) -> Void) {
        guard var memo else { return }
        if id == Library.originalTrack {
            var stand = Take(id: id, file: "", start: 0, duration: 0, made: .now, pass: 0, loose: false, route: "", latency: 0, drift: 0, muted: memo.muted, solo: memo.solo)
            change(&stand)
            memo.muted = stand.muted
            memo.solo = stand.solo
        } else if let index = memo.takes.firstIndex(where: { $0.id == id }) {
            let before = memo.takes[index].nudge
            change(&memo.takes[index])
            let take = memo.takes[index]
            // The next take from the same earphones will be off by as much.
            if take.nudge != before { Self.setNudge(take.nudge, route: take.route) }
        }
        replace(memo)
    }

    func deleteTake(_ take: Take) {
        guard var memo else { return }
        try? library.deleteTake(take, of: &memo)
        replace(memo)
    }

    private func replace(_ memo: Memo) {
        let moved = library.tracks(memo).map(\.offset) != self.memo.map(library.tracks)?.map(\.offset)
        self.memo = memo
        do { try library.save(memo) } catch { note("couldn't save: \(error.localizedDescription)") }
        // Mute and solo change as it plays. A track in another place needs a new run.
        if moved {
            let playing = rolling
            if playing { endRun() }
            setTracks()
            if playing { beginRun(rolling: true) }
        } else {
            rig?.balance(library.tracks(memo))
        }
        memos = library.all()
    }

    // MARK: Recording

    /// What was just sung, and on until `stop`. Pressed on a paused memo, or with the
    /// microphone gone, there's nothing more to come, so it only saves what's held.
    func keep() async {
        guard !recording, !saving, let tape else { return }
        held = tape.held
        let goesOn = rolling && isListening
        guard held > 0 || goesOn else {
            note("nothing to keep")
            return
        }
        tape.keep()
        recording = true
        recordingSince = Date.now.addingTimeInterval(-held)
        note("keep, with \(Int(held)) s held")
        if goesOn { changed() } else { await stop() }
    }

    /// Records with no memo playing. It becomes a memo of its own.
    func startRecording() async {
        guard !recording, !saving else { return }
        await askForMicrophone()
        guard !recording, !saving else { return }
        await load(nil)
        interrupted = false
        guard ready(), reel != nil, let tape else {
            trouble = trouble ?? "can't record: no microphone"
            return
        }
        tape.keep()
        recording = true
        recordingSince = .now
        beginRun(rolling: false, memo: UUID().uuidString)
    }

    /// Ends the recording and pauses, and lists the takes.
    func stop() async {
        guard recording, !saving else { return }
        endRun()
        recording = false
        recordingSince = nil
        saving = true
        pausedSince = .now
        changed()

        // The last of what he sang is still on its way through the phone.
        if let tape, let run = lastRun, isListening {
            let until = (run.end ?? 0) + run.latency
            for _ in 0..<40 where tape.heardUntil < until { try? await Task.sleep(for: .milliseconds(20)) }
        }
        let tape = tape
        self.tape = nil
        ear.tape = nil
        var made: [String] = []
        if let tape { made = await finish(tape, "saved") }
        saving = false
        if let memo, let fresh = library.memo(memo.id) {
            self.memo = fresh
        } else if let new = made.first {
            memo = library.memo(new)
        }
        memos = library.all()
        rest = clamped(rest)
        held = 0
        setTracks()
        startTape()
        changed()
    }

    /// Lists what a tape has, then lets it go. If it can't, the tape stays, and the next
    /// time the app opens it tries again.
    @discardableResult
    private func finish(_ tape: Tape, _ said: String) async -> [String] {
        let library = library
        do {
            let recorded = try await Task.detached {
                try tape.finish { run in
                    let folder = library.folder(run.memo)
                    try library.make(folder)
                    return folder
                }
            }.value
            try library.add(recorded, nudge: Self.nudge)
            tape.discard()
            note("\(said): \(recorded.count == 1 ? "1 take" : "\(recorded.count) takes")")
            return recorded.map(\.run.memo)
        } catch {
            trouble = "couldn't save the take (\(error.localizedDescription)). it's still on the phone: open the app again to retry"
            note("saving failed: \(error)")
            return []
        }
    }

    static func nudge(route: String) -> Double { UserDefaults.standard.double(forKey: "nudge " + route) }
    static func setNudge(_ ms: Double, route: String) { UserDefaults.standard.set(ms, forKey: "nudge " + route) }

    // MARK: Runs

    @ObservationIgnored private var lastRun: Run?

    private func beginRun(rolling: Bool, memo id: String? = nil) {
        guard let rig, rig.isRunning, let id = id ?? memo?.id ?? lastRun?.memo else { return }
        runs += 1
        let run = Run(
            id: runs, reel: reel ?? -1, memo: id, start: rig.now + Self.lead, from: rest, loop: rolling ? loop : nil, rolling: rolling,
            outputLatency: rolling ? rig.outputLatency : 0, inputLatency: rig.inputLatency, route: Session.routeName)
        self.run = run
        checked = false
        pass = 0
        if reel != nil { tape?.note(run) }
        do {
            try rig.play(run)
        } catch {
            note("couldn't play: \(error.localizedDescription)")
            endRun()
            return
        }
        self.rolling = rolling
        pausedSince = nil
        changed()
    }

    /// Ends the run where it is now, or notes it as having got to `time`.
    private func endRun(at time: Double? = nil) {
        guard var run, let rig else { return }
        run.end = max(rig.now, run.start)
        rest = time ?? run.memoTime(at: run.end! - run.start).time
        if run.rolling, run.loop == nil, !recording { rest = min(rest, duration) }
        rig.halt()
        if reel != nil { tape?.note(run) }
        lastRun = run
        self.run = nil
        rolling = false
        position = rest
    }

    /// The memo time leaving the engine now.
    private var now: Double {
        guard let run, let rig else { return rest }
        return run.memoTime(at: max(0, rig.now - run.start)).time
    }

    private func clamped(_ time: Double) -> Double { min(max(0, time), max(0, duration)) }

    private func setTracks() {
        do { try rig?.set(memo.map(library.tracks) ?? []) } catch { note("couldn't open a track: \(error.localizedDescription)") }
        if let memo { rig?.balance(library.tracks(memo)) }
    }

    /// Four times a second: the position, the loop's next passes, and what may have changed.
    private func tick() {
        level = ear.takeLevel()
        guard let rig else { return }
        if let run {
            do { try rig.feed() } catch { note("couldn't read a track: \(error.localizedDescription)") }
            let place = run.memoTime(at: max(0, rig.now - run.start - run.outputLatency))
            position = place.time
            if place.pass != pass {
                pass = place.pass
                // The lock screen counts by itself, and doesn't know it went round.
                changed()
            }
            held = tape?.held ?? 0
            check(run, rig)
            if rolling, run.loop == nil || run.from >= run.loop!.end, !recording, position >= duration {
                endRun(at: duration)
                pausedSince = .now
                changed()
            }
        } else if let since = pausedSince, !recording, !saving, Date.now.timeIntervalSince(since) > Self.patience {
            note("paused for \(Int(Self.patience / 60)) minutes: let go of the microphone")
            shutDown()
            trouble = UIApplication.shared.applicationState == .active ? nil : "not listening: paused too long. open the app to listen again"
            changed()
        }
    }

    /// Puts right what was only known once the run was going: when the engine really
    /// started, and Bluetooth's latency, which settles late.
    private func check(_ old: Run, _ rig: Rig) {
        var run = old
        if run.rolling, !checked, rig.now > run.start + 0.3, let began = rig.began {
            checked = true
            let late = began - run.start
            if abs(late) > 0.0005 {
                note("started \(Session.ms(late)) off; allowed for")
                run.start = began
            }
        }
        if run.rolling, abs(rig.outputLatency - run.outputLatency) > 0.001 { run.outputLatency = rig.outputLatency }
        if abs(rig.inputLatency - run.inputLatency) > 0.001 { run.inputLatency = rig.inputLatency }
        guard run != old else { return }
        self.run = run
        if reel != nil { tape?.note(run) }
    }

    // MARK: The engine

    /// Whether there's an engine to play with, starting one if there isn't.
    private func ready() -> Bool {
        if let rig, rig.isRunning { return true }
        startRig()
        return rig?.isRunning == true
    }

    private func startRig() {
        rig?.stop()
        rig = nil
        reel = nil
        trouble = nil
        do { try Session.activate(microphone) } catch {
            note("the session wouldn't start: \(error.localizedDescription)")
            trouble = "no sound: something else has the audio (a call?). press play to try again"
            return
        }

        let allowed = AVAudioApplication.shared.recordPermission == .granted
        if Self.isSimulator || allowed {
            do { rig = try make(Self.isSimulator ? .itself : .microphone) } catch {
                note("the microphone wouldn't start: \(error.localizedDescription)")
                trouble = UIApplication.shared.applicationState == .active
                    ? "not listening: the microphone wouldn't start"
                    : "not listening: iOS turned the microphone off. open the app to listen again"
            }
        } else {
            trouble = "not listening: allow the microphone in Settings > note"
        }
        if rig == nil {
            do { rig = try make(.nothing) } catch {
                note("the engine wouldn't start: \(error.localizedDescription)")
                trouble = "no sound: \(error.localizedDescription)"
                return
            }
        }
        rigInput = Session.inputUID
        rigOutput = Session.outputUID
        setTracks()
        startTape()
        note("\(reel == nil ? "playing only" : "listening"): \(Session.routeName)")
        startTicking()
    }

    private func make(_ source: Rig.Source) throws -> Rig {
        let ear = ear
        let rig = try Rig(source: source, silent: Self.isSimulator) { ear.hear($0, $1, $2, $3, $4) }
        try rig.start()
        return rig
    }

    /// A tape for the engine's microphone: a new reel on the one there is, or a new one.
    private func startTape() {
        guard let format = rig?.reel else { return }
        do {
            let tape = try tape ?? Tape(in: tapes)
            tape.onFailure = { [weak self] error in
                Task { @MainActor in
                    self?.trouble = "not listening: the phone won't store more (\(error.localizedDescription))"
                    self?.note("the tape stopped: \(error)")
                    self?.changed()
                }
            }
            reel = tape.start(format)
            self.tape = tape
            ear.tape = tape
        } catch {
            reel = nil
            trouble = "not listening: the phone won't store it (\(error.localizedDescription))"
        }
    }

    private func discardTape() {
        tape?.discard()
        tape = nil
        ear.tape = nil
        reel = nil
        held = 0
        startTape()
    }

    private func shutDown() {
        endRun()
        rig?.stop()
        rig = nil
        discardTape()
        pausedSince = nil
        ticker?.invalidate()
        ticker = nil
        Session.deactivate()
    }

    /// A new engine for new earphones, or after a call, going on from where it was.
    private func restartRig(playing: Bool) {
        let wasRecording = recording
        endRun()
        startRig()
        if wasRecording, reel == nil {
            let why = trouble
            Task {
                await stop()
                trouble = "recording stopped: the microphone was taken away. what came before is saved"
                note(why ?? "no microphone")
                changed()
            }
            return
        }
        guard rig?.isRunning == true else { changed(); return }
        if playing { beginRun(rolling: true) } else if wasRecording { beginRun(rolling: false) }
        pausedSince = playing || wasRecording ? nil : .now
        changed()
    }

    private func restartSoon(playing: Bool) {
        resumeAfter = playing || (restart != nil && resumeAfter)
        restart?.cancel()
        // Earphones announce themselves in several steps.
        restart = Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            restart = nil
            guard !interrupted, !saving else { return }
            restartRig(playing: resumeAfter)
        }
    }

    func setInput(_ choice: Microphone) {
        guard choice != microphone else { return }
        microphone = choice
        UserDefaults.standard.set(choice.rawValue, forKey: "microphone")
        if rig != nil { restartRig(playing: rolling) }
    }

    private func askForMicrophone() async {
        guard !Self.isSimulator, AVAudioApplication.shared.recordPermission == .undetermined else { return }
        _ = await AVAudioApplication.requestRecordPermission()
        // Set up without it: start over.
        if rig != nil, reel == nil { shutDown() }
    }

    #if targetEnvironment(simulator)
    nonisolated static let isSimulator = true
    #else
    nonisolated static let isSimulator = false
    #endif

    // MARK: Calls, earphones and the rest

    private func watch() {
        let center = NotificationCenter.default
        func on(_ name: Notification.Name, _ act: @escaping @MainActor (AudioHost, Notification) -> Void) {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                MainActor.assumeIsolated { if let self { act(self, notification) } }
            }
        }
        on(AVAudioSession.interruptionNotification) { $0.interruption($1) }
        on(AVAudioSession.routeChangeNotification) { $0.routeChange($1) }
        on(.AVAudioEngineConfigurationChange) { host, notification in
            guard let engine = notification.object as? AVAudioEngine, engine === host.rig?.engine, !host.interrupted else { return }
            host.note("the engine stopped for a new format")
            let playing = host.rolling
            host.endRun()
            host.restartSoon(playing: playing)
        }
        on(AVAudioSession.mediaServicesWereResetNotification) { host, _ in
            host.note("iOS restarted its audio")
            guard host.rig != nil else { return }
            host.restartRig(playing: host.rolling)
        }
        on(UIApplication.didBecomeActiveNotification) { host, _ in host.cameBack() }
    }

    /// iOS 27 has newer notifications for this and still sends these, which a test can too.
    private func interruption(_ notification: Notification) {
        let info = notification.userInfo
        guard let raw = info?[AVAudioSessionInterruptionTypeKey] as? UInt, let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            guard rig != nil, !interrupted else { return }
            interrupted = true
            resumeAfter = rolling
            endRun()
            let reason = (info?[AVAudioSessionInterruptionReasonKey] as? UInt).flatMap(AVAudioSession.InterruptionReason.init)
            trouble = reason == .builtInMicMuted ? "not listening: the microphone is covered or muted" : "not listening: a call or another app has the audio"
            note("interrupted" + (recording ? ", while recording" : ""))
            changed()
        case .ended:
            guard interrupted else { return }
            interrupted = false
            let options = (info?[AVAudioSessionInterruptionOptionKey] as? UInt).map(AVAudioSession.InterruptionOptions.init) ?? []
            note("interruption over" + (options.contains(.shouldResume) ? "" : ", not told to go on"))
            restartRig(playing: resumeAfter && options.contains(.shouldResume))
        @unknown default: break
        }
    }

    private func routeChange(_ notification: Notification) {
        guard rig != nil, !interrupted else { return }
        let info = notification.userInfo
        let reason = (info?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init) ?? .unknown
        let before = info?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription

        if reason == .oldDeviceUnavailable, let before, Session.isPrivate(before) {
            note("earphones gone: paused")
            resumeAfter = false
            pause()
            restartSoon(playing: false)
        } else if reason == .newDeviceAvailable || Session.inputUID != rigInput || Session.outputUID != rigOutput || rig?.isRunning == false {
            note("route changed: \(Session.routeName)")
            restartSoon(playing: rolling)
        }
    }

    /// Back on screen, where the microphone may be turned on again.
    private func cameBack() {
        if interrupted {
            interrupted = false
            restartRig(playing: false)
        } else if rig != nil, reel == nil, rig?.isRunning == true || rolling {
            restartRig(playing: rolling)
        } else if rig == nil {
            trouble = nil
            changed()
        }
    }

    /// Turns the microphone back on without the app being opened, for the lock screen.
    /// iOS allows it only from an AudioRecordingIntent.
    func listenAgain() {
        interrupted = false
        restartRig(playing: rolling)
    }

    // MARK: Timing

    /// Plays clicks and listens for them, out of the speaker and in at the microphone.
    func checkTiming() async {
        guard !recording, !saving else { return }
        let before = memo?.id
        lateness = "listening for clicks"
        checkingTiming = true
        defer { checkingTiming = false }
        let url = FileManager.default.temporaryDirectory.appending(path: "clicks.wav")
        do {
            try TimingCheck.write(to: url)
            let clicks = try library.bringIn(url, title: "timing check")
            defer { library.delete(clicks.id) }
            await load(clicks.id)
            await play()
            guard rolling, reel != nil else {
                lateness = "can't check: it isn't listening"
                await load(before)
                return
            }
            try await Task.sleep(for: .seconds(1))
            await keep()
            try await Task.sleep(for: .seconds(TimingCheck.length - 0.6))
            await stop()

            if let take = memo?.takes.first {
                let sound = try TimingCheck.samples(of: library.folder(clicks.id).appending(path: take.file))
                if let late = TimingCheck.lateness(of: sound.samples, rate: sound.rate, start: take.start) {
                    let nudge = (-late * 10_000).rounded() / 10
                    lateness = String(format: "takes land %.2f ms %@. new takes are nudged by %.1f", abs(late) * 1000, late < 0 ? "early" : "late", nudge)
                    Self.setNudge(nudge, route: take.route)
                } else {
                    lateness = "couldn't make out the clicks. turn it up, somewhere quiet, or hold the earbud to the mic"
                }
            } else {
                lateness = "nothing was recorded"
            }
            note(lateness ?? "")
        } catch {
            lateness = "couldn't check: \(error.localizedDescription)"
        }
        await load(before)
        memos = library.all()
    }

    // MARK: Telling

    /// Everything a screenshot should show.
    var report: String {
        let place = switch UIApplication.shared.applicationState {
        case .active: "on screen"
        case .inactive: "inactive"
        default: "in the background"
        }
        let run = run.map { "run \($0.id)\($0.rolling ? "" : " (loose)"), latency off \(Session.ms($0.latency))" } ?? "no run"
        return """
        \(state.rawValue), mic \(isListening ? "on" : "off"), \(place), \(run)
        \(Session.report)
        wanted \(microphone.name), nudge \(String(format: "%.1f ms", Self.nudge(route: Session.routeName)))
        """
    }

    private func note(_ line: String) {
        log.insert("\(Date.now.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits).locale(Locale(identifier: "en_GB")))) \(line)", at: 0)
        if log.count > 40 { log.removeLast() }
    }

    private func changed() { onChange?() }

    private func startTicking() {
        guard ticker == nil else { return }
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }
}

/// Between the tap, which calls on a thread of its own, and the tape of the moment.
private final class Ear: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Tape?
    private var peak: Float = 0

    var tape: Tape? {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }

    func hear(_ data: Data, _ frames: Int, _ time: Double, _ sample: Int64, _ loudest: Float) {
        lock.withLock {
            peak = max(peak, loudest)
            return current
        }?.add(data, frames: frames, time: time, sample: sample)
    }

    func takeLevel() -> Float {
        lock.withLock {
            defer { peak = 0 }
            return peak
        }
    }
}
