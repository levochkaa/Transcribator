import Foundation
import Observation

/// Loads and edits the server's transcription settings. Toggles save at once; text fields save after a pause.
@MainActor
@Observable
final class ServerSettingsModel {
    enum Status: Equatable {
        case idle
        case loading
        case loaded
        case failed(String)
    }

    private enum Field { case language, context }

    private(set) var status = Status.idle
    private(set) var response: ServerSettingsResponse?
    private(set) var language = ""
    private(set) var context = ""
    private var drafts: [Field: ServerSettingsChange] = [:]
    private var debounce: Task<Void, Never>?

    var settings: ServerSettings? { response?.settings }

    func load() async {
        status = .loading
        do {
            apply(try await AppSettings.client().settings())
        } catch {
            guard !Self.isCancellation(error) else { return }
            response = nil
            status = .failed(error.localizedDescription)
        }
    }

    /// Enables or disables a model, keeping the server's model order. The last model cannot be disabled.
    func setModel(_ id: String, enabled: Bool) {
        guard var response else { return }
        let known = response.options.models.map(\.id)
        let current = response.settings.models
        var set = Set(current)
        if enabled { set.insert(id) } else if set.count > 1 { set.remove(id) }
        let models = known.filter(set.contains) + current.filter { set.contains($0) && !known.contains($0) }
        guard models != current else { return }
        response.settings.models = models
        self.response = response
        Task { await send([.models(models)]) }
    }

    func setMerger(_ id: String) {
        guard var response, response.settings.merger != id else { return }
        response.settings.merger = id
        self.response = response
        Task { await send([.merger(id)]) }
    }

    func editLanguage(_ text: String) {
        language = text
        schedule(.language, .language(Self.optional(text)))
    }

    func editContext(_ text: String) {
        context = text
        schedule(.context, .context(Self.optional(text)))
    }

    /// Saves pending text edits now, e.g. when the settings screen closes.
    func flush() async {
        debounce?.cancel()
        let changes = Array(drafts.values)
        drafts = [:]
        await send(changes)
    }

    func title(forMerger id: String) -> String {
        switch id {
        case "codex":
            let model = settings?.codexModel ?? "gpt-6-luna"
            return model.contains("luna") ? "Luna" : model
        case "claude":
            let model = settings?.claudeModel ?? "claude-haiku-5-5"
            return model.contains("haiku") ? "Haiku" : model
        case "off": return "Off"
        default: return id
        }
    }

    private func schedule(_ field: Field, _ change: ServerSettingsChange) {
        drafts[field] = change
        debounce?.cancel()
        debounce = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            await self?.flush()
        }
    }

    private func send(_ changes: [ServerSettingsChange]) async {
        guard !changes.isEmpty else { return }
        do {
            apply(try await AppSettings.client().update(changes))
        } catch {
            guard !Self.isCancellation(error) else { return }
            status = .failed(error.localizedDescription)
            // Show what the server really has instead of the optimistic change.
            if let server = try? await AppSettings.client().settings() { apply(server, keepStatus: true) }
        }
    }

    private func apply(_ response: ServerSettingsResponse, keepStatus: Bool = false) {
        self.response = response
        // Keep text the user is still typing.
        if drafts[.language] == nil { language = response.settings.language ?? "" }
        if drafts[.context] == nil { context = response.settings.context ?? "" }
        if !keepStatus { status = .loaded }
    }

    private static func optional(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }
}
