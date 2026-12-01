import Foundation

/// Device-local listening history. An ordered array keeps recency deterministic
/// even when multiple recordings are saved within the same second.
struct PlaybackPositionStore {
    private struct Entry: Codable {
        let id: UUID
        let position: TimeInterval
    }

    private let defaults: UserDefaults
    private let key = "playback.savedPositions"
    static let capacity = 200

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func position(for id: UUID, duration: TimeInterval) -> TimeInterval {
        let saved = entries.first(where: { $0.id == id })?.position ?? 0
        return Self.resumablePosition(saved, duration: duration) ?? 0
    }

    func save(_ position: TimeInterval?, for id: UUID) {
        var updated = entries.filter { $0.id != id }
        if let position { updated.insert(Entry(id: id, position: position), at: 0) }
        defaults.set(try? JSONEncoder().encode(Array(updated.prefix(Self.capacity))), forKey: key)
    }

    private var entries: [Entry] {
        guard let data = defaults.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
    }

    /// A finished (or effectively finished) recording should replay from the beginning.
    static func resumablePosition(_ position: TimeInterval, duration: TimeInterval) -> TimeInterval? {
        guard duration.isFinite, position.isFinite, position > 0, duration - position > 5 else { return nil }
        return position
    }
}

/// One loaded recording's checkpoint cadence. Its clock is supplied by the
/// player so tests can advance it without waiting or constructing audio.
struct PlaybackPositionSession {
    private let id: UUID
    private let store: PlaybackPositionStore
    private var lastSavedAt: TimeInterval
    private(set) var position: TimeInterval?
    static let checkpointInterval: TimeInterval = 15

    init(id: UUID, store: PlaybackPositionStore, duration: TimeInterval, now: TimeInterval) {
        self.id = id
        self.store = store
        lastSavedAt = now
        let restored = store.position(for: id, duration: duration)
        position = restored > 0 ? restored : nil
    }

    /// Flush on pause/seek/stop; otherwise checkpoint every 15 wall-clock
    /// seconds. Crossing the near-end threshold clears immediately.
    mutating func checkpoint(_ time: TimeInterval, duration: TimeInterval, now: TimeInterval, force: Bool = false) {
        let next = PlaybackPositionStore.resumablePosition(time, duration: duration)
        let reachedEnd = next == nil && position != nil
        guard force || reachedEnd || now - lastSavedAt >= Self.checkpointInterval else { return }
        store.save(next, for: id)
        position = next
        lastSavedAt = now
    }

    mutating func finish() {
        store.save(nil, for: id)
        position = nil
    }
}
