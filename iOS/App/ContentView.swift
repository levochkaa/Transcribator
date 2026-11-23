import AVFoundation
import SwiftUI

struct ContentView: View {
    private let controller = TranscriptionController.shared
    private let history = HistoryStore.shared

    @AppStorage(AppSettings.Key.token, store: AppSettings.defaults) private var token = ""
    @State private var showsSettings = false
    @State private var copiedID: HistoryEntry.ID?
    @State private var alert: String?

    var body: some View {
        NavigationStack {
            List {
                if token.isEmpty {
                    Section {
                        Button("Настроить сервер", systemImage: "server.rack") { showsSettings = true }
                    } footer: {
                        Text("Без адреса сервера и токена запись не начнётся.")
                    }
                }
                ForEach(history.entries) { entry in
                    EntryRow(entry: entry, copied: copiedID == entry.id)
                        .contentShape(.rect)
                        .onTapGesture { tap(entry) }
                        .swipeActions(edge: .leading) {
                            Button("Повторить", systemImage: "arrow.clockwise") {
                                Task { await controller.retry(entry) }
                            }
                            .tint(.blue)
                        }
                }
                .onDelete { offsets in
                    history.delete(offsets.map { history.entries[$0].id })
                }
            }
            .overlay {
                if history.entries.isEmpty {
                    ContentUnavailableView(
                        "Записей нет",
                        systemImage: "waveform",
                        description: Text("Назначьте запись на кнопку действия: Настройки → Кнопка действия → Быстрая команда → Transcribator → Транскрибировать.")
                    )
                }
            }
            .navigationTitle("Transcribator")
            .toolbar {
                Button("Настройки", systemImage: "gearshape") { showsSettings = true }
            }
            .safeAreaInset(edge: .bottom) {
                RecordButton(state: controller.state) {
                    do {
                        try await controller.toggle()
                    } catch {
                        alert = error.localizedDescription
                    }
                }
                .padding()
            }
            .sheet(isPresented: $showsSettings) { SettingsView() }
            .alert(alert ?? "", isPresented: Binding { alert != nil } set: { if !$0 { alert = nil } }) {}
        }
        .task {
            if AVAudioApplication.shared.recordPermission == .undetermined {
                _ = await AVAudioApplication.requestRecordPermission()
            }
            await controller.endStaleActivities()
        }
        .onOpenURL(perform: open)
    }

    private func tap(_ entry: HistoryEntry) {
        if let text = entry.text, !text.isEmpty {
            UIPasteboard.general.string = text
            withAnimation { copiedID = entry.id }
        } else if entry.error != nil {
            Task { await controller.retry(entry) }
        }
    }

    private func open(_ url: URL) {
        if AppSettings.apply(configureURL: url) {
            alert = "Сервер настроен."
            return
        }
        #if DEBUG
        if url.host() == "debug", url.path() == "/transcribe",
           let name = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "file" })?.value {
            Task { await controller.debugTranscribe(fileNamed: name) }
        }
        // `transcribator://debug/record` starts a recording and `transcribator://debug/cancel` drops it,
        // to look at the Live Activity on a device without the Action Button.
        if url.host() == "debug", url.path() == "/record" {
            Task { try? await controller.start() }
        }
        if url.host() == "debug", url.path() == "/cancel" {
            Task { await controller.cancel() }
        }
        #endif
    }
}

private struct EntryRow: View {
    let entry: HistoryEntry
    let copied: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let error = entry.error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
            } else if let text = entry.text {
                Text(text.isEmpty ? "Речь не распознана" : text)
                    .foregroundStyle(text.isEmpty ? .secondary : .primary)
            } else {
                Label("Распознаю…", systemImage: "waveform")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Text(entry.date, format: .dateTime.day().month().hour().minute())
                if entry.duration > 0 {
                    Text(Duration.seconds(entry.duration), format: .time(pattern: .minuteSecond))
                }
                Spacer()
                if copied {
                    Label("Скопировано", systemImage: "checkmark")
                        .foregroundStyle(.green)
                } else if entry.error != nil {
                    Text("Нажмите, чтобы повторить")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}

private struct RecordButton: View {
    let state: TranscriptionController.State
    let action: () async -> Void

    var body: some View {
        Button {
            Task { await action() }
        } label: {
            HStack {
                switch state {
                case .idle:
                    Label("Записать", systemImage: "mic.fill")
                case .recording(let since):
                    Label("Стоп", systemImage: "stop.fill")
                    Text(since, style: .timer)
                        .monospacedDigit()
                case .transcribing:
                    ProgressView()
                    Text("Распознаю…")
                }
            }
            .font(.title3.weight(.semibold))
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.glassProminent)
        .tint(state == .idle ? .accentColor : .red)
        .disabled(state == .transcribing)
    }
}
