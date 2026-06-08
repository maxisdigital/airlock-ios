import Foundation

/// Pure-function engine for parsing Derived Metric config and matching the
/// per-metric filter against event data. Script evaluation itself lives in
/// `ScriptEngine.evaluateDerivedMetric`; this engine only handles the
/// orchestration that doesn't need a JS context, so the unit tests can drive
/// it without spinning one up.
///
/// State (last-published values for retention on filter mismatch) lives in
/// `Airlock.swift` alongside the other accumulator-style mutable state — kept
/// out of the engine so the engine itself stays pure and free of side effects.
enum DerivedMetricEngine {

    struct MatchFilter: Equatable {
        let path: String
        let value: String
    }

    struct MetricConfig: Equatable {
        let script: String
        let filter: MatchFilter?
    }

    // MARK: - Config Parsing

    /// Returns nil when the config is missing the required `script` field.
    /// Empty / malformed filters are tolerated — they're treated as if no
    /// filter was set, matching `AccumulatorEngine.parseConfig`'s forgiveness.
    static func parseConfig(_ dict: [String: Any]) -> MetricConfig? {
        guard let script = dict["script"] as? String, !script.isEmpty else {
            return nil
        }

        var filter: MatchFilter? = nil
        if let f = dict["filter"] as? [String: String],
           let path = f["path"], !path.isEmpty,
           let value = f["value"], !value.isEmpty {
            filter = MatchFilter(path: path, value: value)
        }

        return MetricConfig(script: script, filter: filter)
    }

    // MARK: - Filter Matching

    /// True when there's no filter (unconditional) or when the filter's path
    /// resolves to exactly the filter's value in the event data. Defers to
    /// `LookupEngine.resolveValueAtPath` so dot-notation works the same way
    /// as in lookup tables, accumulators, and merchandising rules.
    static func matches(filter: MatchFilter?, eventData: [String: Any]) -> Bool {
        guard let filter else { return true }
        guard let resolved = LookupEngine.resolveValueAtPath(filter.path, in: eventData) else {
            return false
        }
        return resolved == filter.value
    }
}
