import SwiftUI

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(AppSettings.Key.serverURL, store: AppSettings.defaults) private var serverURL = AppSettings.defaultServerURL
    @AppStorage(AppSettings.Key.token, store: AppSettings.defaults) private var token = ""
    @State private var model = ServerSettingsModel()

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Адрес", text: $serverURL)
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Токен", text: $token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    status
                } header: {
                    Text("Сервер")
                } footer: {
                    Text("Настройки ниже хранятся на сервере и общие для приложения, шортката и Мака.")
                }
                if let response = model.response {
                    transcription(response)
                }
                Section("Кнопка действия") {
                    Text("Настройки → Кнопка действия → Быстрая команда → Transcribator → Транскрибировать. Первое нажатие начинает запись, второе останавливает её и копирует текст.")
                        .font(.callout)
                }
                Section("Клавиатура") {
                    Text("Настройки → Основные → Клавиатура → Клавиатуры → Новые клавиатуры → Transcribator, затем включите для неё полный доступ: без него клавиатура не видит сервер. Переключитесь на неё глобусом и нажмите на микрофон; второе нажатие вставит текст и переключит на следующую клавиатуру. Поставьте её последней в списке, чтобы глобус между остальными её не задевал.")
                        .font(.callout)
                }
            }
            .navigationTitle("Настройки")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button("Готово", systemImage: "checkmark") { dismiss() }
            }
            // Reload when the address or token changes; the pause skips requests while typing.
            .task(id: "\(serverURL)\n\(token)") {
                if model.response != nil { try? await Task.sleep(for: .milliseconds(600)) }
                guard !Task.isCancelled else { return }
                await model.load()
            }
            .onDisappear {
                Task { [model] in await model.flush() }
            }
        }
    }

    @ViewBuilder
    private var status: some View {
        switch model.status {
        case .idle:
            EmptyView()
        case .loading:
            HStack {
                Text("Подключение…").foregroundStyle(.secondary)
                Spacer()
                ProgressView()
            }
        case .loaded:
            Label("Подключено", systemImage: "checkmark.circle")
                .foregroundStyle(.secondary)
        case .failed(let message):
            VStack(alignment: .leading, spacing: 8) {
                Text(message).foregroundStyle(.red)
                Button("Повторить") { Task { await model.load() } }
            }
        }
    }

    @ViewBuilder
    private func transcription(_ response: ServerSettingsResponse) -> some View {
        let enabled = response.settings.models
        Section {
            ForEach(response.options.models) { option in
                let isOn = enabled.contains(option.id)
                Toggle(isOn: Binding(get: { isOn }, set: { model.setModel(option.id, enabled: $0) })) {
                    Text(option.id)
                    if !option.available, let note = option.note { Text(note) }
                }
                // An unavailable model can still be turned off; the last enabled one cannot.
                .disabled(isOn ? enabled.count == 1 : !option.available)
            }
        } header: {
            Text("Распознавание")
        } footer: {
            Text("Модели работают параллельно. Если постобработка не удалась, берётся текст первой модели.")
        }

        Section("Постобработка") {
            ForEach(response.options.mergers) { option in
                let isSelected = response.settings.merger == option.id
                Button {
                    model.setMerger(option.id)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.title(forMerger: option.id))
                            if !option.available, let note = option.note {
                                Text(note).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if isSelected { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
                    }
                }
                // Rows read like a picker: primary text, an accent checkmark on the selected one.
                .tint(.primary)
                .disabled(!option.available && !isSelected)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }

        Section {
            TextField("ru, en или пусто", text: Binding(get: { model.language }, set: { model.editLanguage($0) }))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        } header: {
            Text("Язык")
        } footer: {
            Text("Подсказка для моделей. Пусто — язык определяется сам.")
        }

        Section {
            TextField("ArtWorkout, GrowthBook, pull request", text: Binding(get: { model.context }, set: { model.editContext($0) }), axis: .vertical)
                .lineLimit(3...8)
        } header: {
            Text("Контекст")
        } footer: {
            Text("Имена и термины, которые постобработка должна писать правильно.")
        }
    }
}
