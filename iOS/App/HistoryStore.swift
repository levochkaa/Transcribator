import Foundation
import Observation

struct HistoryEntry: Codable, Identifiable, Hashable {
    var id = UUID()
    var date: Date
    var duration: TimeInterval
    var text: String?
    var error: String?
}

/// Recordings and their results in Application Support, newest first.
@MainActor
@Observable
final class HistoryStore {
    static let shared = HistoryStore()
    static let limit = 100

    private(set) var entries: [HistoryEntry] = []
    private let directory = URL.applicationSupportDirectory.appending(path: "Recordings", directoryHint: .isDirectory)
    private var indexURL: URL { directory.appending(path: "history.json") }

    private init() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: indexURL) {
            entries = (try? JSONDecoder().decode([HistoryEntry].self, from: data)) ?? []
        }
    }

    func audioURL(for id: UUID) -> URL {
        directory.appending(path: "\(id.uuidString).m4a")
    }

    func upsert(_ entry: HistoryEntry) {
        if let index = entries.firstIndex(where: { $0.id == entry.id }) {
            entries[index] = entry
        } else {
            entries.insert(entry, at: 0)
            entries.sort { $0.date > $1.date }
        }
        if entries.count > Self.limit {
            for old in entries[Self.limit...] { removeAudio(old.id) }
            entries.removeLast(entries.count - Self.limit)
        }
        save()
    }

    func delete(_ ids: some Sequence<UUID>) {
        let ids = Set(ids)
        ids.forEach(removeAudio)
        entries.removeAll { ids.contains($0.id) }
        save()
    }

    private func removeAudio(_ id: UUID) {
        try? FileManager.default.removeItem(at: audioURL(for: id))
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }
}
