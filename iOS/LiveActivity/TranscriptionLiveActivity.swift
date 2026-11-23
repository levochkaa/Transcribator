import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main
struct TranscribatorWidgets: WidgetBundle {
    var body: some Widget {
        TranscriptionLiveActivity()
    }
}

struct TranscriptionLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: TranscriptionAttributes.self) { context in
            LockScreenView(state: context.state)
                .padding()
        } dynamicIsland: { context in
            let state = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    PhaseIcon(phase: state.phase)
                        .font(.title2)
                        .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    PhaseStatus(state: state)
                        .font(.title3)
                        .padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(state.title)
                        .font(.headline)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    ExpandedControls(state: state)
                }
            } compactLeading: {
                PhaseIcon(phase: state.phase)
            } compactTrailing: {
                PhaseStatus(state: state, compact: true)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .frame(maxWidth: 44)
            } minimal: {
                PhaseIcon(phase: state.phase)
            }
            .keylineTint(.red)
        }
    }
}

private struct LockScreenView: View {
    let state: TranscriptionAttributes.ContentState

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            PhaseIcon(phase: state.phase)
                .font(.title)
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(state.title)
                        .font(.headline)
                    if state.phase == .recording {
                        ElapsedTime(since: state.startedAt)
                            .foregroundStyle(.secondary)
                    }
                }
                if let text = state.text {
                    Text(text)
                        .font(.callout)
                        .lineLimit(3)
                }
            }
            Spacer(minLength: 0)
            if state.phase == .transcribing {
                ProgressView()
            }
            Buttons(phase: state.phase)
        }
    }
}

/// Expanded Dynamic Island: large buttons at the edges, the text between them. The island is too short
/// for a text row above a button row.
///
/// Every phase takes the height of the button row: iOS does not resize the expanded island in time when
/// its content gets shorter, e.g. when Stop turns the recording into "Распознаю…".
private struct ExpandedControls: View {
    let state: TranscriptionAttributes.ContentState

    var body: some View {
        HStack {
            CancelButton()
            Spacer()
            StopButton()
        }
        .hidden()
        .overlay {
            HStack(spacing: 12) {
                switch state.phase {
                case .recording:
                    CancelButton()
                    LevelBars(levels: state.levels)
                        .frame(maxWidth: .infinity)
                    StopButton()
                case .transcribing, .empty:
                    // The recording's levels, frozen. Flat bars on an empty result mean the microphone heard nothing.
                    LevelBars(levels: state.levels, color: .gray)
                case .done:
                    message
                case .failed:
                    CancelButton()
                    message
                    RetryButton()
                }
            }
        }
        .actionButtonStyle()
        .controlSize(.large)
        .font(.title)
    }

    private var message: some View {
        Text(state.text ?? "")
            .font(.callout)
            .lineLimit(3)
            .minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct Buttons: View {
    let phase: TranscriptionAttributes.ContentState.Phase

    var body: some View {
        HStack(spacing: 8) {
            switch phase {
            case .recording:
                CancelButton()
                StopButton()
            case .failed:
                CancelButton()
                RetryButton()
            case .transcribing, .done, .empty:
                EmptyView()
            }
        }
        .actionButtonStyle()
        .font(.title3)
    }
}

/// Microphone levels from the app, so it is clear the recording hears sound. The app sends them about
/// once a second, so the bars move in steps.
private struct LevelBars: View {
    let levels: [Double]
    var color = Color.red

    var body: some View {
        // Padded with silence on the left, so the bars do not shift while the first seconds fill in.
        let count = TranscriptionAttributes.ContentState.levelCount
        let padded = Array(repeating: 0, count: max(count - levels.count, 0)) + levels.suffix(count)
        HStack(spacing: 3) {
            ForEach(padded.indices, id: \.self) { index in
                Capsule()
                    .fill(color)
                    .frame(width: 4, height: 4 + 32 * padded[index])
            }
        }
        .frame(height: 36)
        .accessibilityHidden(true)
    }
}

private struct CancelButton: View {
    var body: some View {
        Button(intent: CancelRecordingIntent()) {
            Label("Закрыть", systemImage: "xmark")
        }
        .tint(.gray)
    }
}

private struct StopButton: View {
    var body: some View {
        Button(intent: StopRecordingIntent()) {
            Label("Остановить", systemImage: "stop.fill")
        }
        .tint(.red)
    }
}

private struct RetryButton: View {
    var body: some View {
        Button(intent: RetryTranscriptionIntent()) {
            Label("Повторить", systemImage: "arrow.clockwise")
        }
        .tint(.blue)
    }
}

private extension View {
    func actionButtonStyle() -> some View {
        labelStyle(.iconOnly)
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.circle)
    }
}

private struct PhaseIcon: View {
    let phase: TranscriptionAttributes.ContentState.Phase

    var body: some View {
        switch phase {
        case .recording:
            Image(systemName: "mic.fill").foregroundStyle(.red)
        case .transcribing:
            Image(systemName: "waveform").foregroundStyle(.orange)
        case .done:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .empty:
            Image(systemName: "mic.slash.fill").foregroundStyle(.secondary)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
        }
    }
}

/// Right side of the island, paired with the phase icon on the left: the timer while recording, a spinner
/// while transcribing, then the recording's length.
private struct PhaseStatus: View {
    let state: TranscriptionAttributes.ContentState
    var compact = false

    var body: some View {
        switch state.phase {
        case .recording:
            ElapsedTime(since: state.startedAt, compact: compact)
        case .transcribing:
            // Fills the space it gets: in the expanded island that is taller than the timer and pushes the bars down.
            ProgressView()
                .tint(.white)
                .frame(maxWidth: 24, maxHeight: 24)
        case .done, .empty, .failed:
            if state.duration > 0 {
                Text(Duration.seconds(state.duration.rounded()), format: .time(pattern: .minuteSecond))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct ElapsedTime: View {
    let since: Date
    /// The timer text takes the width of the longest value in its range. With another Live Activity
    /// running, iOS squeezes the compact island into a narrow pill, so it gets `9:59` instead of
    /// `7:59:59` and stops there after ten minutes.
    var compact = false

    var body: some View {
        Text(timerInterval: since...since.addingTimeInterval(compact ? 599 : 8 * 3600), countsDown: false)
            .monospacedDigit()
            .multilineTextAlignment(.trailing)
    }
}

private extension TranscriptionAttributes.ContentState {
    var title: LocalizedStringResource {
        switch phase {
        case .recording: "Запись"
        case .transcribing: "Распознаю…"
        case .done: "Скопировано"
        case .empty: "Речь не распознана"
        case .failed: "Ошибка"
        }
    }
}

#Preview("Lock Screen", as: .content, using: TranscriptionAttributes()) {
    TranscriptionLiveActivity()
} contentStates: {
    TranscriptionAttributes.ContentState(phase: .recording, startedAt: .now.addingTimeInterval(-42))
    TranscriptionAttributes.ContentState(phase: .transcribing, startedAt: .now, duration: 42)
    TranscriptionAttributes.ContentState(phase: .done, startedAt: .now, text: "Купить молоко и не забыть позвонить Саше насчёт pull request.")
    TranscriptionAttributes.ContentState(phase: .failed, startedAt: .now, text: "Сервер ответил 502: OpenAI timeout")
}

#Preview("Compact", as: .dynamicIsland(.compact), using: TranscriptionAttributes()) {
    TranscriptionLiveActivity()
} contentStates: {
    TranscriptionAttributes.ContentState(phase: .recording, startedAt: .now.addingTimeInterval(-42))
    TranscriptionAttributes.ContentState(phase: .transcribing, startedAt: .now, duration: 42)
    TranscriptionAttributes.ContentState(phase: .done, startedAt: .now, duration: 42, text: "Купить молоко")
}

#Preview("Island", as: .dynamicIsland(.expanded), using: TranscriptionAttributes()) {
    TranscriptionLiveActivity()
} contentStates: {
    TranscriptionAttributes.ContentState(
        phase: .recording, startedAt: .now.addingTimeInterval(-42),
        levels: sampleLevels
    )
    TranscriptionAttributes.ContentState(phase: .transcribing, startedAt: .now, duration: 42, levels: sampleLevels)
    TranscriptionAttributes.ContentState(phase: .done, startedAt: .now, duration: 42, text: "Купить молоко и не забыть позвонить Саше насчёт pull request.")
    TranscriptionAttributes.ContentState(phase: .done, startedAt: .now, duration: 95, text: String(repeating: "Длинная диктовка, которая не помещается в три строки. ", count: 4))
    TranscriptionAttributes.ContentState(phase: .failed, startedAt: .now, duration: 42, text: "Сервер ответил 502: OpenAI timeout")
}

private let sampleLevels = [0.05, 0.1, 0.6, 0.8, 0.45, 0.7, 0.3, 0.05, 0.02, 0.5, 0.9, 0.65, 0.4, 0.75, 0.2, 0.05]
