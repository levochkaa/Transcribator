import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct OpenAITranscriber: Sendable {
    let apiKey: String
    var endpoint = URL(string: "https://api.openai.com/v1/audio/transcriptions")!

    func transcribe(file: URL, model: String, language: String?, prompt: String?) async throws -> String {
        var lastError: Error?
        for attempt in 0..<2 {
            do {
                return try await request(file: file, model: model, language: language, prompt: prompt)
            } catch let error as TranscribatorError {
                // Retry only server-side failures and rate limits.
                guard case .api(_, let status, _) = error, status == 429 || status >= 500, attempt == 0 else { throw error }
                lastError = error
            } catch let error as URLError where error.code != .cancelled && attempt == 0 {
                lastError = error
            }
            try await Task.sleep(for: .seconds(1))
        }
        throw lastError!
    }

    private func request(file: URL, model: String, language: String?, prompt: String?) async throws -> String {
        var form = Multipart()
        form.field("model", model)
        form.field("response_format", "json")
        form.field("temperature", "0")
        if let language, !language.isEmpty { form.field("language", language) }
        if let prompt, !prompt.isEmpty { form.field("prompt", prompt) }
        form.file("file", filename: file.lastPathComponent, contentType: "application/octet-stream", data: try Data(contentsOf: file))

        var request = URLRequest(url: endpoint, timeoutInterval: 300)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue(form.contentType, forHTTPHeaderField: "Content-Type")

        let (data, response) = try await URLSession.shared.upload(for: request, from: form.finished)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let message = (try? JSONDecoder().decode(ErrorResponse.self, from: data))?.error.message
                ?? String(decoding: data.prefix(500), as: UTF8.self)
            throw TranscribatorError.api(model: model, status: status, message: message)
        }
        return try JSONDecoder().decode(TextResponse.self, from: data).text
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private struct TextResponse: Decodable { let text: String }
    private struct ErrorResponse: Decodable {
        struct Body: Decodable { let message: String }
        let error: Body
    }
}
