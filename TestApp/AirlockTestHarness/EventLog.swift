import Foundation

/// Simple observable log that captures events for display in the UI.
@MainActor
final class EventLog: ObservableObject {
    static let shared = EventLog()

    struct Entry: Identifiable {
        let id = UUID()
        let timestamp: Date
        let message: String

        var timeString: String {
            Self.formatter.string(from: timestamp)
        }

        private static let formatter: DateFormatter = {
            let f = DateFormatter()
            f.dateFormat = "HH:mm:ss.SSS"
            return f
        }()
    }

    @Published var entries: [Entry] = []

    func add(_ message: String) {
        let entry = Entry(timestamp: Date(), message: message)
        entries.insert(entry, at: 0)
        // Keep a rolling window
        if entries.count > 200 {
            entries.removeLast()
        }
    }

    func clear() {
        entries.removeAll()
    }
}
