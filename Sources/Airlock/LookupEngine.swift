import Foundation

/// Pure-function lookup-table engine, extracted from `Airlock` for testability.
/// All methods are `internal static` so `AirlockTests` can exercise them directly
/// via `@testable import Airlock` without needing an `ExtensionRuntime`.
enum LookupEngine {

    /// Resolves a dot-notation path against a nested dictionary.
    /// e.g. `"contextdata.screen_name"` navigates `data["contextdata"]["screen_name"]`.
    ///
    /// - Note: `Bool` values bridge to `NSNumber` in Swift, so they coerce to `"1"`/`"0"`,
    ///   not `"true"`/`"false"`. For Analytics event data this is acceptable.
    static func resolveValueAtPath(_ path: String, in data: [String: Any]) -> String? {
        let components = path.split(separator: ".").map(String.init)
        var current: Any = data

        for component in components {
            guard let dict = current as? [String: Any],
                  let next = dict[component] else {
                return nil
            }
            current = next
        }

        if let str = current as? String {
            return str
        } else if let num = current as? NSNumber {
            return num.stringValue
        }
        return nil
    }

    /// Matches a source value against lookup table rows.
    ///
    /// Priority order:
    /// 1. Exact match (first in definition order)
    /// 2. Glob patterns in definition order
    /// 3. `*` wildcard row
    /// 4. Empty string (no match)
    static func matchLookupRows(sourceValue: String, rows: [[String: String]]) -> String {
        var wildcardValue: String?
        var globRows: [(key: String, value: String)] = []

        // First pass: exact matches and wildcard; collect globs for second pass
        for row in rows {
            guard let key = row["key"], let value = row["value"] else { continue }

            if key == "*" {
                wildcardValue = value
            } else if key.contains("*") || key.contains("?") {
                globRows.append((key: key, value: value))
            } else if key == sourceValue {
                return value
            }
        }

        // Second pass: glob patterns in definition order
        for glob in globRows {
            if globMatch(pattern: glob.key, string: sourceValue) {
                return glob.value
            }
        }

        return wildcardValue ?? ""
    }

    /// Simple glob matching supporting `*` (any characters) and `?` (single character).
    static func globMatch(pattern: String, string: String) -> Bool {
        let pattern = Array(pattern)
        let string = Array(string)
        var pi = 0, si = 0
        var starPi = -1, starSi = -1

        while si < string.count {
            if pi < pattern.count && (pattern[pi] == "?" || pattern[pi] == string[si]) {
                pi += 1
                si += 1
            } else if pi < pattern.count && pattern[pi] == "*" {
                starPi = pi
                starSi = si
                pi += 1
            } else if starPi >= 0 {
                pi = starPi + 1
                starSi += 1
                si = starSi
            } else {
                return false
            }
        }

        while pi < pattern.count && pattern[pi] == "*" {
            pi += 1
        }
        return pi == pattern.count
    }
}
