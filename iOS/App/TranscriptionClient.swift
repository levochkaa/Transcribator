import Foundation

/// Talks to the Transcribator server: `POST /transcribe` with raw audio and a plain-text answer,
/// `GET`/`PUT /settings` for the transcription settings shared with the Mac app and the shortcut.
struct TranscriptionClient: Sendable {
    var server: URL
    var token: String

    enum Failure: LocalizedError {
        case notConfigured
        case unauthorized
        case server(status: Int, message: String)

        var errorDescription: String? {
            switch self {
            case .notConfigured: "Сервер не настроен. Откройте Transcribator → Настройки."
            case .unauthorized: "Сервер не принял токен."
            case .server(let status, let message): "Сервер ответил \(status): \(message)"
            }
        }
    }

    func transcribe(file: URL) async throws -> String {
        var request = URLRequest(url: server.appending(path: "transcribe"), timeoutInterval: 120)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("audio/mp4", forHTTPHeaderField: "Content-Type")
        request.setValue("text/plain", forHTTPHeaderField: "Accept")

        let (data, response) = try await URLSession.shared.upload(for: request, fromFile: file)
        let body = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        try check(response, body: body)
        return body
    }

    func settings() async throws -> ServerSettingsResponse {
        try await send(settingsRequest(method: "GET"))
    }

    /// Sends only the changed keys; the server keeps the rest.
    func update(_ changes: [ServerSettingsChange]) async throws -> ServerSettingsResponse {
        var request = settingsRequest(method: "PUT")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body = changes.reduce(into: [String: Any]()) { $0.merge($1.body) { _, new in new } }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return try await send(request)
    }

    private func settingsRequest(method: String) -> URLRequest {
        var request = URLRequest(url: server.appending(path: "settings"), timeoutInterval: 20)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    private func send(_ request: URLRequest) async throws -> ServerSettingsResponse {
        let (data, response) = try await URLSession.shared.data(for: request)
        try check(response, body: String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        return try JSONDecoder().decode(ServerSettingsResponse.self, from: data)
    }

    private func check(_ response: URLResponse, body: String) throws {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status != 200 else { return }
        if status == 401 { throw Failure.unauthorized }
        let message = body.isEmpty ? HTTPURLResponse.localizedString(forStatusCode: status) : String(body.prefix(300))
        throw Failure.server(status: status, message: message)
    }
}

/// Transcription settings stored on the server, the same keys as in the Mac app's config.
struct ServerSettings: Decodable, Sendable, Equatable {
    var models: [String]
    var language: String?
    var context: String?
    var merger: String
    var codexModel: String?
    var claudeModel: String?
}

struct ServerSettingsResponse: Decodable, Sendable, Equatable {
    struct Option: Decodable, Sendable, Equatable, Identifiable {
        let id: String
        let available: Bool
        let note: String?
    }

    struct Options: Decodable, Sendable, Equatable {
        let models: [Option]
        let mergers: [Option]
    }

    var settings: ServerSettings
    var options: Options
}

enum ServerSettingsChange: Sendable {
    case models([String])
    case merger(String)
    case language(String?)
    case context(String?)

    /// `null` clears an optional value on the server.
    var body: [String: Any] {
        switch self {
        case .models(let models): ["models": models]
        case .merger(let merger): ["merger": merger]
        case .language(let language): ["language": language.map { $0 as Any } ?? NSNull()]
        case .context(let context): ["context": context.map { $0 as Any } ?? NSNull()]
        }
    }
}
