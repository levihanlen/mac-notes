import ActivityKit
import AppIntents

/// The card on the lock screen: whether it's listening, and keep or stop.
struct ListeningActivity: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        enum Mode: String, Codable { case listening, paused, recording, deaf }

        var mode: Mode
        var title: String
        /// When recording began, for a clock that runs by itself.
        var since: Date?
    }
}

/// What the card's buttons do. Both the app and the card have these types, and iOS runs
/// them in the app, which fills in `act`.
@MainActor
enum CardButton {
    static var act: ((Press) async -> Void)?

    enum Press { case keep, stop, listen }
}

struct KeepIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Keep"
    static let isDiscoverable = false
    static let authenticationPolicy = IntentAuthenticationPolicy.alwaysAllowed

    func perform() async throws -> some IntentResult {
        await CardButton.act?(.keep)
        return .result()
    }
}

struct StopIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Stop"
    static let isDiscoverable = false
    static let authenticationPolicy = IntentAuthenticationPolicy.alwaysAllowed

    func perform() async throws -> some IntentResult {
        await CardButton.act?(.stop)
        return .result()
    }
}

/// An AudioRecordingIntent may turn the microphone on while the app is in the background,
/// which nothing else may.
struct ListenIntent: LiveActivityIntent, AudioRecordingIntent {
    static let title: LocalizedStringResource = "Listen"
    static let isDiscoverable = false
    static let authenticationPolicy = IntentAuthenticationPolicy.alwaysAllowed

    func perform() async throws -> some IntentResult {
        await CardButton.act?(.listen)
        return .result()
    }
}
