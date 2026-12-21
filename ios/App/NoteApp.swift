import SwiftUI

@main
struct NoteApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        WindowGroup {
            Screens(host: delegate.host)
                .preferredColorScheme(.dark)
                .onOpenURL { url in Task { await delegate.host.bringIn(url) } }
        }
    }
}

/// Holds the sound for as long as the app runs, whether or not there's a window: a button
/// on the lock screen can start the app without one.
@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    let host = AudioHost()
    private var nowPlaying: NowPlaying?
    private var card: Card?

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let nowPlaying = NowPlaying(host)
        let card = Card(host)
        host.onChange = {
            nowPlaying.update()
            card.update()
        }
        self.nowPlaying = nowPlaying
        self.card = card
        #if targetEnvironment(simulator)
        // Something to play for Walk/WalkTests.swift, which can't get at the Files picker.
        if ProcessInfo.processInfo.environment["CLICKS"] == "1" {
            let url = FileManager.default.temporaryDirectory.appending(path: "clicks.wav")
            try? TimingCheck.write(to: url)
            Task { await host.bringIn(url) }
        }
        #endif
        return true
    }
}

struct Screens: View {
    let host: AudioHost
    @State private var showsNote = ProcessInfo.processInfo.environment["SCREEN"] == "note"
    /// Kept once opened, so going back to the sound doesn't load the page again.
    @State private var noteOpened = false

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                SoundScreen(host: host).opacity(showsNote ? 0 : 1)
                if noteOpened || showsNote { NoteScreen().opacity(showsNote ? 1 : 0) }
            }
            HStack(spacing: 0) {
                tab("sound", chosen: !showsNote) { showsNote = false }
                tab("/note", chosen: showsNote) {
                    noteOpened = true
                    showsNote = true
                }
            }
        }
        .background(.black)
    }

    private func tab(_ word: String, chosen: Bool, _ go: @escaping () -> Void) -> some View {
        Button(action: go) {
            Text(word)
                .fontWeight(chosen ? .semibold : .regular)
                .foregroundStyle(chosen ? Ink.darkest : Ink.dark)
                .frame(maxWidth: .infinity, minHeight: 48)
                .contentShape(.rect)
        }
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}
