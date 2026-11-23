import Foundation

/// Connection settings in the App Group's UserDefaults, which the keyboard reads too.
/// Views bind to the same keys with @AppStorage(store: AppSettings.defaults).
/// Transcription settings live on the server and are shared with the Mac app and the shortcut.
enum AppSettings {
    /// `TRANSCRIBATOR_SERVER_URL` from `Local.xcconfig`, empty without it.
    static let defaultServerURL = Bundle.main.object(forInfoDictionaryKey: "TranscribatorServerURL") as? String ?? ""
    static let appGroup = "group.com.levochkaa.Transcribator"

    enum Key {
        static let serverURL = "serverURL"
        static let token = "token"
    }

    /// The keyboard can read the group only with full access; without it the suite falls back to its own defaults.
    static var defaults: UserDefaults { UserDefaults(suiteName: appGroup) ?? .standard }

    /// Builds before the keyboard kept the address and token in the app's standard defaults.
    static func migrateToAppGroup() {
        let group = defaults
        for key in [Key.serverURL, Key.token] where group.object(forKey: key) == nil {
            if let value = UserDefaults.standard.string(forKey: key) { group.set(value, forKey: key) }
        }
    }

    static var serverURL: String { defaults.string(forKey: Key.serverURL) ?? defaultServerURL }
    static var token: String { defaults.string(forKey: Key.token) ?? "" }

    static func client() throws -> TranscriptionClient {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let server = URL(string: serverURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              server.scheme?.hasPrefix("http") == true, !token.isEmpty
        else { throw TranscriptionClient.Failure.notConfigured }
        return TranscriptionClient(server: server, token: token)
    }

    /// Applies `transcribator://configure?url=…&token=…`. Returns false for other links.
    static func apply(configureURL url: URL) -> Bool {
        guard url.scheme == "transcribator", url.host() == "configure",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        else { return false }
        for item in items {
            guard let value = item.value else { continue }
            switch item.name {
            case "url": defaults.set(value, forKey: Key.serverURL)
            case "token": defaults.set(value, forKey: Key.token)
            default: break
            }
        }
        return true
    }
}
