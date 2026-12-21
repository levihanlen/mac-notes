import ActivityKit

/// Puts the card on the lock screen while there's an engine running, and keeps it right.
/// iOS lets an app put one up only while it's on screen, so it goes up at the first play.
@MainActor
final class Card {
    private let host: AudioHost
    private var card: Activity<ListeningActivity>?
    private var shown: ListeningActivity.ContentState?

    init(_ host: AudioHost) {
        self.host = host
        // One left over from a run of the app that crashed.
        for old in Activity<ListeningActivity>.activities { Task { await old.end(nil, dismissalPolicy: .immediate) } }

        CardButton.act = { [weak self] press in
            switch press {
            case .keep: await host.keep()
            case .stop: await host.stop()
            case .listen: host.listenAgain()
            }
            await self?.update()?.value
        }
    }

    @discardableResult
    func update() -> Task<Void, Never>? {
        let state = state
        guard state != shown else { return nil }
        shown = state
        guard let state else {
            let old = card
            card = nil
            return Task { await old?.end(nil, dismissalPolicy: .immediate) }
        }
        let content = ActivityContent(state: state, staleDate: nil)
        // He may have swiped the last one away.
        if let card, card.activityState == .active { return Task { await card.update(content) } }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return nil }
        card = try? Activity.request(attributes: ListeningActivity(), content: content)
        if card == nil { shown = nil }
        return nil
    }

    private var state: ListeningActivity.ContentState? {
        let title = host.memo?.title ?? "new recording"
        if host.recording { return .init(mode: .recording, title: title, since: host.recordingSince) }
        if host.trouble != nil { return .init(mode: .deaf, title: title) }
        if host.rolling || host.saving { return .init(mode: .listening, title: title) }
        return host.isListening && host.memo != nil ? .init(mode: .paused, title: title) : nil
    }
}
