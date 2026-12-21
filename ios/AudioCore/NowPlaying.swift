import MediaPlayer

/// The lock screen's player and the button on the EarPods: one press plays or pauses, two
/// skip on, three skip back.
@MainActor
final class NowPlaying {
    static let skip = 15.0

    private let host: AudioHost

    init(_ host: AudioHost) {
        self.host = host
        let center = MPRemoteCommandCenter.shared()

        func on(_ command: MPRemoteCommand, _ act: @escaping @MainActor (AudioHost, MPRemoteCommandEvent) async -> Void) {
            command.isEnabled = true
            command.addTarget { event in
                MainActor.assumeIsolated {
                    guard host.memo != nil else { return .noSuchContent }
                    Task { await act(host, event) }
                    return .success
                }
            }
        }
        on(center.playCommand) { host, _ in await host.play() }
        on(center.pauseCommand) { host, _ in host.pause() }
        on(center.togglePlayPauseCommand) { host, _ in await host.toggle() }
        center.skipForwardCommand.preferredIntervals = [NSNumber(value: Self.skip)]
        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: Self.skip)]
        on(center.skipForwardCommand) { host, _ in host.skip(Self.skip) }
        on(center.skipBackwardCommand) { host, _ in host.skip(-Self.skip) }
        // What two and three presses on the earphones send.
        on(center.nextTrackCommand) { host, _ in host.skip(Self.skip) }
        on(center.previousTrackCommand) { host, _ in host.skip(-Self.skip) }
        on(center.changePlaybackPositionCommand) { host, event in
            if let event = event as? MPChangePlaybackPositionCommandEvent { host.seek(event.positionTime) }
        }
    }

    func update() {
        guard let memo = host.memo else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: memo.title,
            MPMediaItemPropertyArtist: host.recording ? "recording" : host.isListening ? "listening" : "not listening",
            MPMediaItemPropertyPlaybackDuration: host.duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: host.position,
            MPNowPlayingInfoPropertyPlaybackRate: host.rolling ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
    }
}
