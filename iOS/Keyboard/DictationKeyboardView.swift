import SwiftUI

/// A glass mic button in the middle. While recording, a capsule with the waveform and the timer grows out of it,
/// the button turns into stop, and a cross on the left discards the recording.
struct DictationKeyboardView: View {
    let model: DictationModel
    @Namespace private var glass

    var body: some View {
        VStack(spacing: 14) {
            GlassEffectContainer(spacing: 14) {
                HStack(spacing: 10) {
                    if isRecording {
                        Button("Отменить запись", systemImage: "xmark", action: model.discard)
                            .labelStyle(.iconOnly)
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 52, height: 52)
                            .contentShape(.circle)
                            .buttonStyle(.plain)
                            .glassEffect(.regular.interactive(), in: .circle)
                            .glassEffectID("cancel", in: glass)

                        RecordingCapsule(levels: model.levels, since: recordingStart)
                            .glassEffect(.regular, in: .capsule)
                            .glassEffectID("capsule", in: glass)
                    }
                    MainButton(model: model)
                        .glassEffectID("main", in: glass)
                }
            }
            caption
                .font(.footnote.weight(.medium))
                .foregroundStyle(captionStyle)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .padding(.horizontal, 24)
                .frame(height: 34, alignment: .top)
                .contentTransition(.opacity)
        }
        .padding(.bottom, 40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .bottom) {
            HStack {
                if model.showsGlobe {
                    CornerButton(title: "Следующая клавиатура", systemImage: "globe", action: model.switchKeyboard)
                }
                Spacer()
                CornerButton(title: "Удалить", systemImage: "delete.left", action: model.deleteBackward)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
        .animation(.spring(duration: 0.4, bounce: 0.18), value: model.state)
    }

    @ViewBuilder
    private var caption: some View {
        switch model.state {
        case .idle: Text("Нажмите и говорите")
        case .starting: Text("Включаю микрофон…")
        case .recording: Text("Нажмите ещё раз, чтобы вставить")
        case .transcribing: Text("Распознаю…")
        case .inserted: Text("Вставлено")
        case .failed(let message): Text(message)
        }
    }

    private var captionStyle: AnyShapeStyle {
        if case .failed = model.state { AnyShapeStyle(.orange) } else { AnyShapeStyle(.secondary) }
    }

    private var isRecording: Bool {
        if case .recording = model.state { true } else { false }
    }

    private var recordingStart: Date {
        if case .recording(let since) = model.state { since } else { .now }
    }
}

private struct MainButton: View {
    let model: DictationModel

    var body: some View {
        Button(action: model.tap) {
            ZStack {
                switch model.state {
                case .starting, .transcribing:
                    ProgressView().controlSize(.large).tint(.white)
                default:
                    Image(systemName: symbol)
                        .font(.system(size: 26, weight: .semibold))
                        .contentTransition(.symbolEffect(.replace))
                }
            }
            .foregroundStyle(.white)
            .frame(width: 72, height: 72)
            .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .glassEffect(glass, in: .circle)
        // No .disabled: it would dim the spinner; DictationModel.tap() ignores taps while busy.
        .accessibilityLabel(accessibilityLabel)
    }

    private var glass: Glass {
        switch model.state {
        case .recording: .regular.tint(.red).interactive()
        case .inserted: .regular.tint(.green).interactive()
        case .failed: .regular.tint(.orange).interactive()
        default: .regular.tint(.blue).interactive()
        }
    }

    private var symbol: String {
        switch model.state {
        case .recording: "stop.fill"
        case .inserted: "checkmark"
        case .failed: "arrow.clockwise"
        default: "mic.fill"
        }
    }

    private var accessibilityLabel: String {
        switch model.state {
        case .recording: "Остановить и вставить"
        case .failed: "Повторить"
        default: "Диктовать"
        }
    }
}

private struct RecordingCapsule: View {
    let levels: [Double]
    let since: Date

    var body: some View {
        HStack(spacing: 12) {
            Waveform(levels: levels)
            Text(timerInterval: since...Date.distantFuture, countsDown: false)
                .font(.subheadline.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 40, alignment: .trailing)
        }
        .padding(.horizontal, 18)
        .frame(height: 52)
    }
}

/// Bars from recent input levels, newest on the right.
private struct Waveform: View {
    let levels: [Double]

    var body: some View {
        HStack(spacing: 2.5) {
            ForEach(levels.indices, id: \.self) { index in
                Capsule()
                    .fill(.primary)
                    .frame(width: 3, height: 3 + 25 * levels[index])
                    .opacity(0.35 + 0.65 * Double(index) / Double(max(levels.count - 1, 1)))
            }
        }
        .frame(height: 28)
        .animation(.linear(duration: 0.06), value: levels)
        .accessibilityHidden(true)
    }
}

private struct CornerButton: View {
    let title: String
    let systemImage: String
    let action: () -> Void

    var body: some View {
        Button(title, systemImage: systemImage, action: action)
            .labelStyle(.iconOnly)
            .font(.system(size: 18, weight: .medium))
            .foregroundStyle(.primary)
            .frame(width: 46, height: 46)
            .contentShape(.circle)
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
    }
}
