import AppIntents
import SwiftUI
import WidgetKit

@main
struct ActivityCards: WidgetBundle {
    var body: some Widget { ListeningCard() }
}

struct ListeningCard: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: ListeningActivity.self) { context in
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Status(state: context.state).font(.headline)
                    Text(context.state.title).font(.subheadline).foregroundStyle(Ink.dark).lineLimit(1)
                }
                Spacer(minLength: 12)
                PressButton(mode: context.state.mode).font(.title3.weight(.semibold))
            }
            .padding(16)
            .foregroundStyle(Ink.darkest)
            .activityBackgroundTint(.black)
            .activitySystemActionForegroundColor(Ink.darkest)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { Status(state: context.state).padding(.leading, 6) }
                DynamicIslandExpandedRegion(.trailing) { PressButton(mode: context.state.mode) }
            } compactLeading: {
                Image(systemName: context.state.mode.symbol)
            } compactTrailing: {
                if let since = context.state.since { Text(since, style: .timer).frame(maxWidth: 44) }
            } minimal: {
                Image(systemName: context.state.mode.symbol)
            }
            .keylineTint(Ink.dark)
        }
    }
}

private struct Status: View {
    let state: ListeningActivity.ContentState

    var body: some View {
        switch state.mode {
        case .listening: Text("listening")
        case .paused: Text("paused")
        case .deaf: Text("not listening")
        case .recording:
            if let since = state.since { Text("recording \(Text(since, style: .timer))") } else { Text("recording") }
        }
    }
}

private struct PressButton: View {
    let mode: ListeningActivity.ContentState.Mode

    var body: some View {
        Group {
            switch mode {
            case .listening, .paused: Button(intent: KeepIntent()) { label("keep") }
            case .recording: Button(intent: StopIntent()) { label("stop") }
            case .deaf: Button(intent: ListenIntent()) { label("listen") }
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(.black)
        .background(Ink.darkest, in: .capsule)
    }

    private func label(_ word: String) -> some View {
        Text(word).padding(.horizontal, 26).padding(.vertical, 13)
    }
}

private extension ListeningActivity.ContentState.Mode {
    var symbol: String {
        switch self {
        case .listening: "ear"
        case .paused: "pause"
        case .recording: "record.circle"
        case .deaf: "mic.slash"
        }
    }
}
