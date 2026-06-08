import Foundation

/// Pure-function engine for building Adobe Analytics `&&products` strings from
/// structured product data. Extracted for testability — no `ExtensionRuntime`
/// or JS context, so `AirlockTests` can drive it directly.
///
/// The `&&products` format is one of Adobe's gnarlier wire formats:
///
///   Category;Product;Quantity;Price;event1=val|event2=val;eVar1=val|eVar2=val
///
/// Multiple products are comma-separated. Reserved characters in any field
/// (`|`, `;`, `,`) would tear the format apart, so the engine sanitises by
/// replacing them with safe substitutes the same way the web-side
/// AA Product String Builder extension does.
enum ProductStringEngine {

    // MARK: - Inputs

    /// A single product is just the raw dictionary from contextdata. Keys are
    /// resolved per-product via dot-notation paths defined in the action's
    /// FieldMapping, so the engine doesn't impose a schema on the input.
    typealias Product = [String: Any]

    /// Where a field's value comes from when building each product's slice of
    /// the string. The same enum is reused for category, merchandising eVar
    /// values, and merchandising event values — the action UI surfaces three
    /// different shapes but the runtime only needs these three resolutions.
    enum ValueSource: Equatable {
        case none                   // No value (e.g. counter event with no =N)
        case literal(String)        // Hardcoded string
        case objectKey(String)      // Dot-notation path within the product
    }

    /// One row in the merchandising eVars or custom events table.
    /// `condition` is nil to apply unconditionally. `isBooleanEvent` is event-only —
    /// when true, the resolved value is coerced from "true"/"false" to "1"/"0".
    struct MerchandisingRule {
        let condition: MatchFilter?
        let target: String          // "eVar15" or "event20"
        let valueSource: ValueSource
        let isBooleanEvent: Bool
    }

    /// `path` + `value` exact-match filter, consistent with #32 / #33's MatchFilter
    /// shape so the per-row condition is familiar to anyone who has configured
    /// a lookup table or accumulator.
    struct MatchFilter: Equatable {
        let path: String
        let value: String
    }

    /// How to read each product's core fields. Anything left nil/`.none` is
    /// emitted as an empty slot in the final string, which is valid &&products.
    struct FieldMapping {
        let idSource: ValueSource           // Required — products without an ID are skipped
        let category: ValueSource           // Optional; .none → empty category slot
        let quantityKey: String?            // Optional
        let unitPriceKey: String?           // Optional
    }

    // MARK: - Formatting

    /// Builds the full `&&products` string. Returns "" when no product produces output
    /// (e.g. all rows missing the ID field), so callers can decide whether to write
    /// the contextdata key at all.
    static func format(
        products: [Product],
        mapping: FieldMapping,
        merchEvars: [MerchandisingRule],
        merchEvents: [MerchandisingRule]
    ) -> String {
        products
            .compactMap { formatSingle(product: $0, mapping: mapping, merchEvars: merchEvars, merchEvents: merchEvents) }
            .joined(separator: ",")
    }

    private static func formatSingle(
        product: Product,
        mapping: FieldMapping,
        merchEvars: [MerchandisingRule],
        merchEvents: [MerchandisingRule]
    ) -> String? {
        // Without an ID there's no meaningful product to emit. Quietly drop the
        // row rather than producing a slot with an empty Product field, which
        // would create an unparseable hit downstream.
        guard let rawID = resolve(mapping.idSource, in: product), !rawID.isEmpty else {
            return nil
        }
        let id = sanitise(rawID)
        let category = sanitise(resolve(mapping.category, in: product) ?? "")
        let quantity = mapping.quantityKey.flatMap { LookupEngine.resolveValueAtPath($0, in: product) } ?? ""
        let unitPrice = mapping.unitPriceKey.flatMap { LookupEngine.resolveValueAtPath($0, in: product) } ?? ""
        let totalPrice = computeTotal(quantity: quantity, unitPrice: unitPrice)

        let events = merchEvents
            .compactMap { renderMerchEvent(rule: $0, product: product) }
            .joined(separator: "|")
        let evars = merchEvars
            .compactMap { renderMerchEvar(rule: $0, product: product) }
            .joined(separator: "|")

        // Always emit all six semicolon-separated slots so the resulting string
        // is unambiguously parseable, even when trailing slots are empty.
        // Sanitise quantity and totalPrice as well — a comma in a locale-formatted
        // quantity ("2,5") or a free-form price would otherwise tear the wire format.
        return "\(category);\(id);\(sanitise(quantity));\(sanitise(totalPrice));\(events);\(evars)"
    }

    // MARK: - Merchandising helpers

    private static func renderMerchEvar(rule: MerchandisingRule, product: Product) -> String? {
        guard conditionMatches(rule.condition, product: product) else { return nil }
        guard let value = resolve(rule.valueSource, in: product), !value.isEmpty else { return nil }
        return "\(rule.target)=\(sanitise(value))"
    }

    private static func renderMerchEvent(rule: MerchandisingRule, product: Product) -> String? {
        guard conditionMatches(rule.condition, product: product) else { return nil }

        // Counter events with no value source: just the event name.
        let resolved = resolve(rule.valueSource, in: product)
        guard let raw = resolved, !raw.isEmpty else {
            return rule.target
        }

        let value = rule.isBooleanEvent ? coerceBoolean(raw) : raw
        return "\(rule.target)=\(sanitise(value))"
    }

    /// Returns the set of product-scoped custom event NAMES that any product
    /// would emit. Callers (the action handler) auto-add these to `&&events`
    /// so an analyst doesn't have to declare them twice. The set is built from
    /// rules only, not from per-product evaluation — every configured event
    /// name shows up in &&events even if no product matched its condition.
    /// Adobe Analytics will simply not count an event that doesn't appear on
    /// any product slice, so this is safe.
    static func customEventNames(merchEvents: [MerchandisingRule]) -> [String] {
        var seen = Set<String>()
        var ordered: [String] = []
        for rule in merchEvents where !seen.contains(rule.target) {
            seen.insert(rule.target)
            ordered.append(rule.target)
        }
        return ordered
    }

    // MARK: - Condition matching

    static func conditionMatches(_ condition: MatchFilter?, product: Product) -> Bool {
        guard let condition else { return true }
        guard let actual = LookupEngine.resolveValueAtPath(condition.path, in: product) else {
            return false
        }
        // condition.value may be a literal or a glob (`*`, `?`); globMatch handles both
        // since a pattern with no metacharacters reduces to a normal equality check.
        return LookupEngine.globMatch(pattern: condition.value, string: actual)
    }

    // MARK: - Value resolution

    static func resolve(_ source: ValueSource, in product: Product) -> String? {
        switch source {
        case .none:
            return nil
        case .literal(let s):
            return s.isEmpty ? nil : s
        case .objectKey(let path):
            return LookupEngine.resolveValueAtPath(path, in: product)
        }
    }

    // MARK: - Sanitisation

    /// Replace the four characters that have structural meaning in the &&products
    /// wire format with safe substitutes, matching the web-side AA Product String
    /// Builder extension's behaviour. `=` is the target/value separator inside
    /// the events and evars slots — without stripping it, a value like
    /// `"red=primary"` from a CMS would mis-parse downstream.
    static func sanitise(_ s: String) -> String {
        var out = s
        out = out.replacingOccurrences(of: "|", with: "~")
        out = out.replacingOccurrences(of: ";", with: ":")
        out = out.replacingOccurrences(of: ",", with: ".")
        out = out.replacingOccurrences(of: "=", with: "-")
        return out
    }

    // MARK: - Price

    /// If both quantity and unit price parse as numbers, return their product
    /// formatted with at most 2 decimal places (trailing zeros trimmed). If
    /// only one is provided, the engine passes the unit price through as-is —
    /// the Analytics convention for "we know per-unit price but not quantity".
    /// If neither parses, return "" so the price slot is just empty.
    static func computeTotal(quantity: String, unitPrice: String) -> String {
        if let q = Double(quantity), let p = Double(unitPrice) {
            return formatPrice(q * p)
        }
        // Fall back to whatever's there. Analytics accepts a price without a quantity.
        if !unitPrice.isEmpty { return unitPrice }
        return ""
    }

    private static func formatPrice(_ value: Double) -> String {
        if value == value.rounded() {
            return String(format: "%.0f", value)
        }
        // Round half-away-from-zero to 2 decimals; trim trailing zeros.
        var s = String(format: "%.2f", value)
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return s
    }

    // MARK: - Boolean coercion

    private static func coerceBoolean(_ s: String) -> String {
        switch s.lowercased() {
        case "true", "yes", "1":  return "1"
        case "false", "no", "0":  return "0"
        default:                   return s
        }
    }

    // MARK: - Product array parsing

    /// Resolves the product array from event data. Supports three input shapes:
    /// - Native array of dictionaries (`[[String: Any]]`)
    /// - Single dictionary at the path (auto-wrapped into a one-element array)
    /// - JSON string at the path (parsed via JSONSerialization)
    /// Returns an empty array on any failure so the caller can decide whether
    /// to emit nothing or fall back.
    static func extractProductArray(at path: String, from eventData: [String: Any]) -> [Product] {
        let raw = resolveAny(path: path, in: eventData)

        if let arr = raw as? [[String: Any]] {
            return arr
        }
        if let dict = raw as? [String: Any] {
            return [dict]
        }
        if let str = raw as? String, let data = str.data(using: .utf8) {
            if let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                return arr
            }
            if let single = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return [single]
            }
        }
        return []
    }

    /// Walks a dot-notation path and returns the raw object (any type), not the
    /// String coercion LookupEngine.resolveValueAtPath does. Needed because the
    /// product array is a non-string value type.
    private static func resolveAny(path: String, in data: [String: Any]) -> Any? {
        var current: Any = data
        for part in path.split(separator: ".") {
            guard let dict = current as? [String: Any], let next = dict[String(part)] else {
                return nil
            }
            current = next
        }
        return current
    }
}
