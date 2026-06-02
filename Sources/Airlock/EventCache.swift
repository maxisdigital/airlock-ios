/// Fixed-capacity FIFO cache for track event data, keyed by event UUID string.
///
/// Used by `Airlock` to look up the original event payload when a rules
/// consequence fires. Not thread-safe — the caller is responsible for
/// synchronising access (Airlock uses its serial `queue`).
struct EventCache {
    private var entries: [String: [String: Any]] = [:]
    private var order: [String] = []
    private let capacity: Int

    init(capacity: Int = 50) {
        self.capacity = capacity
    }

    /// Inserts an entry, evicting the oldest if at capacity.
    mutating func store(id: String, data: [String: Any]?) {
        entries[id] = data
        order.append(id)

        if order.count > capacity {
            let oldestID = order.removeFirst()
            entries.removeValue(forKey: oldestID)
        }
    }

    /// Looks up and atomically removes an entry. Returns `nil` for unknown IDs.
    mutating func consume(id: String) -> [String: Any]? {
        guard let data = entries.removeValue(forKey: id) else { return nil }
        if let index = order.firstIndex(of: id) {
            order.remove(at: index)
        }
        return data
    }
}
