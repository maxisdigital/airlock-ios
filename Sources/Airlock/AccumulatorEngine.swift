import Foundation

/// Pure-function accumulator engine, extracted for testability.
/// All methods are `internal static` so `AirlockTests` can exercise them directly
/// via `@testable import Airlock` without needing an `ExtensionRuntime`.
enum AccumulatorEngine {

    struct AccumulatorState {
        var count: Int = 0          // count mode only
        var sum: Double = 0.0       // sum and average modes
        var sampleCount: Int = 0    // average denominator (kept separate from `count` so the two modes don't share state if a user switches modes)
        var currentMax: Double? = nil
        var currentMin: Double? = nil
        var items: [String] = []    // collect_distinct, preserves insertion order
    }

    struct MatchFilter {
        let path: String
        let value: String
    }

    struct AccumulatorConfig {
        let mode: String
        let persistence: String
        let incrementFilter: MatchFilter?
        let decrementFilter: MatchFilter?
        let valueKey: String?
        let itemCap: Int
    }

    // MARK: - Config Parsing

    static func parseConfig(_ dict: [String: Any]) -> AccumulatorConfig? {
        guard let mode = dict["mode"] as? String,
              ["count", "sum", "average", "max", "min", "collect_distinct"].contains(mode) else {
            return nil
        }

        let persistence = (dict["persistence"] as? String) ?? "session"

        let incrementFilter: MatchFilter?
        if let f = dict["incrementFilter"] as? [String: String],
           let path = f["path"], !path.isEmpty,
           let value = f["value"] {
            incrementFilter = MatchFilter(path: path, value: value)
        } else {
            incrementFilter = nil
        }

        let decrementFilter: MatchFilter?
        if (mode == "count" || mode == "sum"),
           let f = dict["decrementFilter"] as? [String: String],
           let path = f["path"], !path.isEmpty,
           let value = f["value"] {
            decrementFilter = MatchFilter(path: path, value: value)
        } else {
            decrementFilter = nil
        }

        let valueKey = dict["valueKey"] as? String
        let itemCap = dict["itemCap"] as? Int ?? 0

        return AccumulatorConfig(
            mode: mode,
            persistence: persistence,
            incrementFilter: incrementFilter,
            decrementFilter: decrementFilter,
            valueKey: valueKey,
            itemCap: itemCap
        )
    }

    // MARK: - Filter Matching

    static func matches(filter: MatchFilter, eventData: [String: Any]) -> Bool {
        guard let resolved = LookupEngine.resolveValueAtPath(filter.path, in: eventData) else {
            return false
        }
        return resolved == filter.value
    }

    // MARK: - Update

    static func update(state: AccumulatorState, config: AccumulatorConfig, eventData: [String: Any]) -> AccumulatorState {
        let isIncrement: Bool
        let isDecrement: Bool

        if let filter = config.incrementFilter {
            isIncrement = matches(filter: filter, eventData: eventData)
        } else {
            isIncrement = true
        }

        if let filter = config.decrementFilter {
            isDecrement = matches(filter: filter, eventData: eventData)
        } else {
            isDecrement = false
        }

        // If both filters match the same event, increment wins
        if isIncrement {
            return applyIncrement(state: state, config: config, eventData: eventData)
        } else if isDecrement {
            return applyDecrement(state: state, config: config, eventData: eventData)
        }

        return state
    }

    private static func resolveNumericValue(config: AccumulatorConfig, eventData: [String: Any]) -> Double? {
        guard let valueKey = config.valueKey,
              let raw = LookupEngine.resolveValueAtPath(valueKey, in: eventData) else {
            return nil
        }
        return Double(raw)
    }

    private static func applyIncrement(state: AccumulatorState, config: AccumulatorConfig, eventData: [String: Any]) -> AccumulatorState {
        var s = state

        switch config.mode {
        case "count":
            s.count += 1

        case "sum":
            guard let value = resolveNumericValue(config: config, eventData: eventData) else { return state }
            s.sum += value

        case "average":
            guard let value = resolveNumericValue(config: config, eventData: eventData) else { return state }
            s.sum += value
            s.sampleCount += 1

        case "max":
            guard let value = resolveNumericValue(config: config, eventData: eventData) else { return state }
            if let current = s.currentMax {
                if value > current { s.currentMax = value }
            } else {
                s.currentMax = value
            }

        case "min":
            guard let value = resolveNumericValue(config: config, eventData: eventData) else { return state }
            if let current = s.currentMin {
                if value < current { s.currentMin = value }
            } else {
                s.currentMin = value
            }

        case "collect_distinct":
            guard let valueKey = config.valueKey,
                  let raw = LookupEngine.resolveValueAtPath(valueKey, in: eventData) else {
                return state
            }
            if s.items.contains(raw) {
                return state
            }
            if config.itemCap > 0 && s.items.count >= config.itemCap {
                return state
            }
            s.items.append(raw)

        default:
            break
        }

        return s
    }

    private static func applyDecrement(state: AccumulatorState, config: AccumulatorConfig, eventData: [String: Any]) -> AccumulatorState {
        var s = state

        switch config.mode {
        case "count":
            s.count = max(0, s.count - 1)

        case "sum":
            guard let value = resolveNumericValue(config: config, eventData: eventData) else { return state }
            s.sum = max(0, s.sum - value)

        default:
            break
        }

        return s
    }

    // MARK: - Output

    static func outputValue(state: AccumulatorState, mode: String) -> String {
        switch mode {
        case "count":
            return "\(state.count)"

        case "sum":
            return formatDouble(state.sum)

        case "average":
            guard state.sampleCount > 0 else { return "" }
            return formatDouble(state.sum / Double(state.sampleCount))

        case "max":
            guard let value = state.currentMax else { return "" }
            return formatDouble(value)

        case "min":
            guard let value = state.currentMin else { return "" }
            return formatDouble(value)

        case "collect_distinct":
            return state.items.joined(separator: ",")

        default:
            return ""
        }
    }

    private static func formatDouble(_ value: Double) -> String {
        guard !value.isNaN, !value.isInfinite else { return "0" }
        if value == value.rounded() {
            return String(format: "%.0f", value)
        }
        // Cap precision at 4 fractional digits and strip trailing zeros so that
        // averages with floating-point error (e.g. 3.3333333333333335) come out as "3.3333"
        // rather than the full IEEE-754 representation Swift's default uses.
        var s = String(format: "%.4f", value)
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return s
    }

    // MARK: - Persistence

    static func serialize(state: AccumulatorState) -> [String: Any] {
        var dict: [String: Any] = [
            "count": state.count,
            "sum": state.sum,
            "sampleCount": state.sampleCount
        ]
        if let max = state.currentMax { dict["currentMax"] = max }
        if let min = state.currentMin { dict["currentMin"] = min }
        if !state.items.isEmpty { dict["items"] = state.items }
        return dict
    }

    static func deserialize(_ dict: [String: Any]) -> AccumulatorState {
        var state = AccumulatorState()
        state.count = dict["count"] as? Int ?? 0
        state.sum = dict["sum"] as? Double ?? 0.0
        state.sampleCount = dict["sampleCount"] as? Int ?? 0
        state.currentMax = dict["currentMax"] as? Double
        state.currentMin = dict["currentMin"] as? Double
        if let items = dict["items"] as? [String] {
            state.items = items
        }
        return state
    }
}
