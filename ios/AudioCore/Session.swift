import AVFAudio

/// The microphones he can choose between.
enum Microphone: String, CaseIterable, Codable, Identifiable {
    case phone, wired, airpods

    var id: String { rawValue }

    var name: String {
        switch self {
        case .phone: "phone mic"
        case .wired: "EarPods mic"
        case .airpods: "AirPods mic"
        }
    }

    fileprivate func matches(_ port: AVAudioSessionPortDescription) -> Bool {
        switch self {
        case .phone: port.portType == .builtInMic
        // EarPods with a USB-C plug can call themselves a USB microphone.
        case .wired: port.portType == .headsetMic || port.portType == .usbAudio
        case .airpods: port.portType == .bluetoothHFP || port.portType == .bluetoothLE
        }
    }
}

/// The app's place in the phone's audio: which microphone, which earphones, and how long
/// each takes.
enum Session {
    private static var session: AVAudioSession { .sharedInstance() }

    /// Sets up the wanted microphone, or the phone's own when that one isn't there, and
    /// takes the audio over.
    static func activate(_ wanted: Microphone) throws {
        // Out of the loudspeaker when nothing is plugged in, never the earpiece. The music
        // goes to AirPods in full quality (A2DP) and their microphone stays off, except
        // when it's the one chosen: then the high quality link where they have it, and
        // the phone-call one (HFP) where they don't.
        var options: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .allowBluetoothA2DP]
        if wanted == .airpods { options.formUnion([.bluetoothHighQualityRecording, .allowBluetoothHFP]) }
        if session.category != .playAndRecord || session.categoryOptions != options || session.mode != .default {
            try session.setCategory(.playAndRecord, mode: .default, options: options)
        }
        // A ringing phone shouldn't end a recording; only answering it.
        try? session.setPrefersNoInterruptionsFromSystemAlerts(true)
        // Pulled out earphones are ours to handle: the music pauses, the microphone needn't.
        try? session.setPrefersInterruptionOnRouteDisconnect(false)
        try? session.setPreferredSampleRate(48000)
        try? session.setPreferredIOBufferDuration(0.02)
        try session.setActive(true)

        let inputs = session.availableInputs ?? []
        let port = inputs.first(where: wanted.matches) ?? inputs.first(where: Microphone.phone.matches)
        if port?.uid != session.preferredInput?.uid || port?.uid != inputUID { try? session.setPreferredInput(port) }
    }

    /// Lets other apps' audio come back.
    static func deactivate() { try? session.setActive(false, options: .notifyOthersOnDeactivation) }

    static func available() -> [Microphone] {
        Microphone.allCases.filter { choice in
            // AirPods aren't listed as a microphone while the music has them in A2DP.
            if choice == .airpods { return hasBluetooth }
            return (session.availableInputs ?? []).contains(where: choice.matches)
        }
    }

    private static var hasBluetooth: Bool {
        let bluetooth: [AVAudioSession.Port] = [.bluetoothA2DP, .bluetoothHFP, .bluetoothLE]
        return session.currentRoute.outputs.contains { bluetooth.contains($0.portType) }
            || (session.availableInputs ?? []).contains(where: Microphone.airpods.matches)
    }

    static var microphone: Microphone? {
        session.currentRoute.inputs.first.flatMap { port in Microphone.allCases.first { $0.matches(port) } }
    }

    static var inputUID: String? { session.currentRoute.inputs.first?.uid }
    static var outputUID: String? { session.currentRoute.outputs.first?.uid }

    static var inputLatency: Double { session.inputLatency }
    static var outputLatency: Double { session.outputLatency }

    /// What's left over after the latencies depends on the pair, so a nudge is kept by it.
    static var routeName: String { "\(name(session.currentRoute.inputs)) > \(name(session.currentRoute.outputs))" }

    static func isPrivate(_ route: AVAudioSessionRouteDescription) -> Bool {
        route.outputs.contains { $0.portType != .builtInSpeaker && $0.portType != .builtInReceiver }
    }

    /// The session in a line or two, for a screenshot to tell what happened.
    static var report: String {
        let input = session.currentRoute.inputs.first
        var link = ""
        if let high = input?.bluetoothMicrophoneExtension?.highQualityRecording {
            link = high.isEnabled ? " (high quality)" : high.isSupported ? " (phone-call quality; could be high)" : " (phone-call quality)"
        }
        return """
        in \(name(session.currentRoute.inputs))\(link), out \(name(session.currentRoute.outputs))
        \(Int(session.sampleRate)) Hz, latency in \(ms(session.inputLatency)) out \(ms(session.outputLatency)), buffer \(ms(session.ioBufferDuration))
        """
    }

    static func ms(_ seconds: Double) -> String { String(format: "%.1f ms", seconds * 1000) }

    private static func name(_ ports: [AVAudioSessionPortDescription]) -> String {
        ports.isEmpty ? "none" : ports.map { "\($0.portName) [\($0.portType.rawValue)]" }.joined(separator: " + ")
    }
}
