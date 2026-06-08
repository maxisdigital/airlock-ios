import Foundation

/// Pure-function engine for parsing, merging, and serialising Adobe Analytics
/// `&&events` strings. Extracted for testability — no `ExtensionRuntime` or
/// JS context needed, so `AirlockTests` can exercise it directly via
/// `@testable import Airlock`.
///
/// `&&events` is a comma-separated list where each entry has the shape
/// `eventName[:serialID][=value]`. Examples:
///
///   event1                      counter event
///   event1=5                    numeric/currency event
///   event1:ORD-99               serialised counter event
///   event1:ORD-99=49.99         serialised + valued event
///
/// On mobile, Processing Rules cannot attach serialisation IDs, so this engine
/// is what makes deduplication achievable from a Launch rule.
enum EventSerializerEngine {

    /// One entry in an `&&events` string.
    struct EventEntry: Equatable {
        var name: String        // "event1", "purchase", etc.
        var serialID: String?   // dedup ID, e.g. "ORD-99"; nil for counter events
        var value: String?      // numeric value as string; nil if no value
    }

    // MARK: - Parsing

    /// Parses a raw `&&events` string into structured entries.
    ///
    /// Permissive on input — empty entries, stray whitespace, and malformed
    /// segments are skipped rather than rejected. This mirrors how Adobe's
    /// own libraries treat the value: a missing/garbage events string should
    /// never crash event processing, just produce fewer events.
    static func parse(_ raw: String) -> [EventEntry] {
        var result: [EventEntry] = []
        for segment in raw.split(separator: ",", omittingEmptySubsequences: true) {
            let trimmed = segment.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            if let entry = parseSingle(trimmed) {
                result.append(entry)
            }
        }
        return result
    }

    private static func parseSingle(_ segment: String) -> EventEntry? {
        // Split name from the (possibly empty) suffix containing `:serialID`
        // and/or `=value`. We look for the first `:` and `=` and slice in order.
        var name = segment
        var serialID: String? = nil
        var value: String? = nil

        // `=value` can appear after either the name (`event1=5`) or the serial
        // ID (`event1:ABC=5`). Split on the first `=` to peel the value off,
        // then handle the colon on whatever remains.
        if let equalsRange = name.firstIndex(of: "=") {
            let v = String(name[name.index(after: equalsRange)...])
            value = v.isEmpty ? nil : v
            name = String(name[..<equalsRange])
        }

        if let colonRange = name.firstIndex(of: ":") {
            let id = String(name[name.index(after: colonRange)...])
            serialID = id.isEmpty ? nil : id
            name = String(name[..<colonRange])
        }

        let cleanName = name.trimmingCharacters(in: .whitespaces)
        guard !cleanName.isEmpty else { return nil }
        return EventEntry(name: cleanName, serialID: serialID, value: value)
    }

    // MARK: - Formatting

    /// Serialises entries back into the `&&events` comma-separated form.
    /// Preserves the order of `entries` so callers control event ordering.
    static func format(_ entries: [EventEntry]) -> String {
        entries.map(formatSingle).joined(separator: ",")
    }

    /// Reserved characters in the `&&events` wire format. If any of these
    /// appear in a field, the next parse will mis-split the entry — e.g. a
    /// serial ID containing `,` would be read as a new event. We strip them
    /// at format time rather than failing loudly so a bad input from a
    /// helper (or untrusted upstream `&&events` string) degrades gracefully.
    private static let reservedChars: Set<Character> = [",", ":", "="]

    private static func sanitise(_ s: String) -> String {
        String(s.filter { !reservedChars.contains($0) })
    }

    private static func formatSingle(_ entry: EventEntry) -> String {
        var s = sanitise(entry.name)
        if let id = entry.serialID, !id.isEmpty { s += ":\(sanitise(id))" }
        if let v = entry.value, !v.isEmpty { s += "=\(sanitise(v))" }
        return s
    }

    // MARK: - Merging

    /// Merges `new` entries into `existing`. When the same event name appears
    /// in both lists, the entry from `new` replaces the one in `existing` —
    /// the action is the explicit user intent, so it wins. Events from
    /// `existing` that aren't touched by `new` are preserved in their original
    /// position.
    ///
    /// New events not present in `existing` are appended in their declared order.
    static func merge(existing: [EventEntry], new: [EventEntry]) -> [EventEntry] {
        // Build a lookup of new entries by name for O(1) override checks,
        // and a set of names we've already consumed so we don't append them again.
        var overridesByName: [String: EventEntry] = [:]
        var orderOfNew: [String] = []
        for entry in new {
            if overridesByName[entry.name] == nil {
                orderOfNew.append(entry.name)
            }
            overridesByName[entry.name] = entry
        }

        var result: [EventEntry] = []
        var consumed = Set<String>()

        // Walk existing in order, substituting overrides as we go.
        for entry in existing {
            if let override = overridesByName[entry.name] {
                result.append(override)
                consumed.insert(entry.name)
            } else {
                result.append(entry)
            }
        }

        // Append any new entries that weren't overrides of existing ones.
        for name in orderOfNew where !consumed.contains(name) {
            if let entry = overridesByName[name] {
                result.append(entry)
            }
        }

        return result
    }

    // MARK: - Convenience

    /// One-shot: parse the existing string, merge new entries, format back.
    /// Useful for callers (action handler, JS helper) that only ever need
    /// the end-to-end transformation.
    static func mergeIntoString(existing: String, newEntries: [EventEntry]) -> String {
        let parsed = parse(existing)
        let merged = merge(existing: parsed, new: newEntries)
        return format(merged)
    }

    // MARK: - Serial ID Generation

    /// Generates a serial ID suitable for Adobe Analytics event serialisation.
    ///
    /// Adobe truncates serialisation IDs to 20 bytes and requires alphanumeric
    /// characters only, so `UUID().uuidString` (36 chars with hyphens) doesn't
    /// fit. Instead we emit `<13-digit ms epoch><7 random alphanumeric>` =
    /// exactly 20 chars.
    ///
    /// The leading ms timestamp makes the ID monotonic and human-debuggable
    /// (it sorts chronologically). The 7-char random suffix gives ~78 billion
    /// values per millisecond, so collisions across a single company's user
    /// base are vanishingly unlikely.
    static func generateSerialID() -> String {
        let ms = Int(Date().timeIntervalSince1970 * 1000)
        let chars = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        let suffix = String((0..<7).map { _ in chars.randomElement()! })
        return "\(ms)\(suffix)"
    }
}
