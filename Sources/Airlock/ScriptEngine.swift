import JavaScriptCore

/// Sandboxed JavaScript evaluation engine.
///
/// Owns the `JSContext` lifecycle (sandbox setup, prototype freezing, eval/Function
/// blocking), IIFE wrapping, timeout with context reset, and JSValue-to-Swift coercion.
/// Not thread-safe — the caller is responsible for synchronising access.
final class ScriptEngine {

    /// The result of evaluating a rule script against event data.
    enum RuleOutcome {
        /// Script ran and returned a result dictionary.
        case success([String: Any])
        /// Script threw an exception; original event data is passed through unchanged.
        case scriptError([String: Any], errorMessage: String)
        /// Script evaluation timed out; context was reset.
        case timedOut
    }

    private var jsContext: JSContext
    private let timeout: TimeInterval
    private let logLabel: String

    /// Concurrent queue for JS execution. Concurrent so that a timed-out
    /// (stuck) evaluation does not block a fresh evaluation after context reset.
    private let evaluationQueue = DispatchQueue(
        label: "com.maxisdigital.airlock.evaluation",
        attributes: .concurrent
    )

    init(timeout: TimeInterval = 2.0, logLabel: String = "Airlock") {
        self.timeout = timeout
        self.logLabel = logLabel
        self.jsContext = Self.makeSandboxedContext(logLabel: logLabel)
    }

    // MARK: - Rule Evaluation

    /// Evaluates a rule script with both `event` and `sharedState` parameters.
    /// Returns `nil` when the script returns null/undefined (event suppression)
    /// or when the evaluation times out.
    func evaluateRule(script: String, eventData: [String: Any], sharedState: [String: Any]) -> RuleOutcome? {
        let ctx = jsContext
        ctx.setObject(sharedState, forKeyedSubscript: "sharedState" as NSString)
        ctx.setObject(eventData, forKeyedSubscript: "event" as NSString)
        ctx.exception = nil

        let wrapped = "(function(event, sharedState) { \(script) })(event, sharedState);"

        var evaluationResult: [String: Any]?
        var evaluationError: String?
        let group = DispatchGroup()
        group.enter()

        evaluationQueue.async {
            let jsResult = ctx.evaluateScript(wrapped)
            if let exception = ctx.exception {
                evaluationError = exception.description
                ctx.exception = nil
            } else if jsResult?.isArray == true {
                // JSValue.toDictionary() happily converts arrays to numeric-keyed
                // NSDictionaries, which would dispatch an unusable event payload.
                // Android's `as? NativeObject` cast rejects NativeArray and
                // suppresses; reject here to match. See §2 of evaluation-contract.md.
                evaluationResult = nil
            } else {
                evaluationResult = jsResult?.toDictionary() as? [String: Any]
            }
            group.leave()
        }

        if group.wait(timeout: .now() + timeout) == .timedOut {
            resetContext()
            return .timedOut
        }

        if let error = evaluationError {
            return .scriptError(eventData, errorMessage: error)
        }

        return evaluationResult.map { .success($0) }
    }

    // MARK: - Macro Evaluation

    /// The result of evaluating a macro script.
    enum MacroOutcome {
        /// Script ran and returned a value.
        case success(Any)
        /// Script returned null/undefined or threw an error.
        case empty
        /// Script evaluation timed out; context was reset.
        case timedOut
    }

    /// Evaluates a macro script with `sharedState` only (no `event` parameter).
    func evaluateMacro(script: String, sharedState: [String: Any]) -> MacroOutcome {
        let ctx = jsContext
        ctx.setObject(sharedState, forKeyedSubscript: "sharedState" as NSString)
        // Macros must not see a stale `event` left behind by a previous
        // evaluateRule / evaluateDerivedMetric call — both share this JSContext
        // and macros don't bind event as an IIFE parameter, so without an
        // explicit clear here, `event` resolves to the prior call's global.
        ctx.setObject(JSValue(undefinedIn: ctx) as Any, forKeyedSubscript: "event" as NSString)
        ctx.exception = nil

        let wrapped = "(function(sharedState) { \(script) })(sharedState);"

        var result: Any?
        var evaluationError: String?
        let group = DispatchGroup()
        group.enter()

        evaluationQueue.async {
            let jsResult = ctx.evaluateScript(wrapped)
            if let exception = ctx.exception {
                evaluationError = exception.description
                ctx.exception = nil
            } else if let value = jsResult, !value.isNull, !value.isUndefined {
                result = Self.coerceJSValue(value)
            }
            group.leave()
        }

        if group.wait(timeout: .now() + timeout) == .timedOut {
            resetContext()
            return .timedOut
        }

        if evaluationError != nil {
            return .empty
        }

        return result.map { .success($0) } ?? .empty
    }

    // MARK: - Derived Metric Evaluation

    /// Evaluates a derived-metric script with both `event` and `sharedState` bound,
    /// returning a single coerced value. Differs from `evaluateRule` in two ways:
    /// the script returns a value (not a dict), and the result is folded into the
    /// same `MacroOutcome` shape `evaluateMacro` uses so callers can apply the
    /// same fail-open policy.
    func evaluateDerivedMetric(script: String, eventData: [String: Any], sharedState: [String: Any]) -> MacroOutcome {
        let ctx = jsContext
        ctx.setObject(sharedState, forKeyedSubscript: "sharedState" as NSString)
        ctx.setObject(eventData, forKeyedSubscript: "event" as NSString)
        ctx.exception = nil

        let wrapped = "(function(event, sharedState) { \(script) })(event, sharedState);"

        var result: Any?
        var evaluationError: String?
        let group = DispatchGroup()
        group.enter()

        evaluationQueue.async {
            let jsResult = ctx.evaluateScript(wrapped)
            if let exception = ctx.exception {
                evaluationError = exception.description
                ctx.exception = nil
            } else if let value = jsResult, !value.isNull, !value.isUndefined {
                result = Self.coerceJSValue(value)
            }
            group.leave()
        }

        if group.wait(timeout: .now() + timeout) == .timedOut {
            resetContext()
            return .timedOut
        }

        if evaluationError != nil {
            return .empty
        }

        return result.map { .success($0) } ?? .empty
    }

    // MARK: - Internals

    private func resetContext() {
        jsContext = Self.makeSandboxedContext(logLabel: logLabel)
    }

    /// Coerces a non-null, non-undefined JSValue into the most appropriate Swift type.
    static func coerceJSValue(_ value: JSValue) -> Any? {
        if value.isBoolean {
            return value.toBool()
        } else if value.isNumber {
            return value.toNumber()
        } else if value.isString {
            return value.toString()
        } else if let dict = value.toDictionary() {
            return dict
        } else if let arr = value.toArray() {
            return arr
        }
        return nil
    }

    /// Creates a sandboxed JSContext with frozen prototypes and blocked escape hatches.
    static func makeSandboxedContext(logLabel: String = "Airlock") -> JSContext {
        let ctx = JSContext()! // swiftlint:disable:this force_unwrapping
        ctx.evaluateScript("""
        // ── Block constructor chain escape to Function ──
        Object.defineProperty(Object.prototype, 'constructor', {
            value: undefined, writable: false, configurable: false
        });

        // ── Freeze all built-in prototypes ──
        Object.freeze(Object.prototype);
        Object.freeze(Array.prototype);
        Object.freeze(String.prototype);
        Object.freeze(Number.prototype);
        Object.freeze(Boolean.prototype);
        Object.freeze(Date.prototype);
        Object.freeze(RegExp.prototype);
        Object.freeze(Error.prototype);
        Object.freeze(Function.prototype);

        // ── Remove dangerous reflection/introspection APIs ──
        delete Object.getPrototypeOf;
        delete Object.setPrototypeOf;
        delete Object.defineProperty;
        delete Object.defineProperties;
        delete Object.getOwnPropertyDescriptor;
        delete Object.getOwnPropertyDescriptors;
        delete Object.freeze;
        delete Object.seal;
        delete Object.preventExtensions;

        // ── Disable dynamic code execution ──
        var eval = undefined;
        var Function = undefined;
        var setTimeout = undefined;
        var setInterval = undefined;
        var setImmediate = undefined;

        // ── serializeEvent() helper for Set Serialized Events parity ──
        // Mirrors the Swift EventSerializerEngine: parses any existing
        // event.contextdata['&&events'], merges in the new entry with action-wins
        // semantics, writes the result back. Operates on the script's `event`
        // variable, which is set per-evaluation by evaluateRule().
        //
        // Usage:
        //   serializeEvent('event1', 'ORD-99')         serialised counter
        //   serializeEvent('event1', 'ORD-99', 49.99)  serialised + value
        //   serializeEvent('event1', null, 49.99)      counter with value
        //   serializeEvent('event1')                   plain counter
        function serializeEvent(name, serialID, value) {
            if (typeof name !== 'string' || name.length === 0) return;
            // `event` is bound for rule evaluation but NOT for macro evaluation.
            // Use typeof so the unbound case is a guard rather than a ReferenceError.
            if (typeof event === 'undefined' || !event) return;

            // Strip reserved wire-format chars so user-supplied IDs/values can't
            // forge new entries on the next parse. Matches EventSerializerEngine.sanitise.
            function clean(s) {
                return String(s).replace(/[,:=]/g, '');
            }

            event.contextdata = event.contextdata || {};
            var raw = event.contextdata['&&events'] || '';

            var parsed = [];
            var segs = raw.split(',');
            for (var i = 0; i < segs.length; i++) {
                var seg = segs[i].replace(/^\\s+|\\s+$/g, '');
                if (!seg) continue;
                var n = seg, sid = null, val = null;
                var eq = n.indexOf('=');
                if (eq >= 0) { val = n.substring(eq + 1) || null; n = n.substring(0, eq); }
                var co = n.indexOf(':');
                if (co >= 0) { sid = n.substring(co + 1) || null; n = n.substring(0, co); }
                n = n.replace(/^\\s+|\\s+$/g, '');
                if (n) parsed.push({ name: n, serialID: sid, value: val });
            }

            var cleanName = clean(name);
            var override = {
                name: cleanName,
                serialID: (serialID !== undefined && serialID !== null && serialID !== '') ? clean(serialID) : null,
                value:    (value    !== undefined && value    !== null && value    !== '') ? clean(value)    : null
            };

            var found = false;
            for (var j = 0; j < parsed.length; j++) {
                if (parsed[j].name === cleanName) { parsed[j] = override; found = true; break; }
            }
            if (!found) parsed.push(override);

            var out = [];
            for (var k = 0; k < parsed.length; k++) {
                var p = parsed[k];
                var s = p.name;
                if (p.serialID) s += ':' + p.serialID;
                if (p.value)    s += '=' + p.value;
                out.push(s);
            }
            event.contextdata['&&events'] = out.join(',');
        }

        // ── buildProductString() helper for Product String Builder parity ──
        // Constructs Adobe's `&&products` wire format from an array of product
        // objects and per-row config. Mirrors the Swift ProductStringEngine
        // behaviour: sanitises reserved chars (| ; ,), multiplies quantity by
        // unit price, applies per-product conditions, and coerces boolean
        // event flags. Writes the result to event.contextdata['&&products'].
        //
        // Usage:
        //   buildProductString({
        //     products: [{name:'T',cat:'A',qty:'2',price:'9.99'}],
        //     idKey: 'name',
        //     categoryKey: 'cat',           // or categoryLiteral
        //     quantityKey: 'qty',
        //     unitPriceKey: 'price',
        //     evars: [{target:'eVar15', objectKey:'color'}],
        //     events: [{target:'event20'}, {target:'event30', objectKey:'on_sale', isBoolean:true}],
        //     reset: true
        //   });
        function buildProductString(opts) {
            if (typeof event === 'undefined' || !event) return;
            opts = opts || {};
            if (!opts.products || !opts.products.length || !opts.idKey) return;

            function sanProd(s) {
                // Mirror ProductStringEngine.sanitise — four reserved chars in &&products:
                // | (item sep in events/evars), ; (slot sep), , (product sep),
                // = (target/value sep within events/evars).
                return String(s).replace(/\\|/g, '~').replace(/;/g, ':').replace(/,/g, '.').replace(/=/g, '-');
            }
            function pathLookup(obj, path) {
                if (typeof path !== 'string' || !path) return undefined;
                var parts = path.split('.');
                var cur = obj;
                for (var i = 0; i < parts.length; i++) {
                    if (cur === null || typeof cur !== 'object') return undefined;
                    cur = cur[parts[i]];
                }
                return cur;
            }
            function asString(v) {
                return (v === null || v === undefined) ? '' : String(v);
            }
            function computeTotal(q, p) {
                var qn = parseFloat(q), pn = parseFloat(p);
                if (!isNaN(qn) && !isNaN(pn)) {
                    var t = qn * pn;
                    if (t === Math.floor(t)) return String(Math.floor(t));
                    return String(parseFloat(t.toFixed(2)));
                }
                return p || '';
            }
            function conditionMatches(cond, product) {
                if (!cond || !cond.path) return true;
                var actual = asString(pathLookup(product, cond.path));
                if (!actual) return false;
                // No glob in JS helper for v1; analysts who need globbing should
                // use the standalone action which goes through Swift's LookupEngine.
                return actual === String(cond.value);
            }
            function coerceBool(s) {
                var v = String(s).toLowerCase();
                if (v === 'true' || v === 'yes' || v === '1') return '1';
                if (v === 'false' || v === 'no' || v === '0') return '0';
                return String(s);
            }
            function rowValue(rule, product) {
                if (rule.objectKey) return asString(pathLookup(product, rule.objectKey));
                if (rule.literal !== undefined && rule.literal !== null) return String(rule.literal);
                return '';
            }

            var slices = [];
            for (var i = 0; i < opts.products.length; i++) {
                var p = opts.products[i];
                var id = asString(pathLookup(p, opts.idKey));
                if (!id) continue;
                var category;
                if (opts.categoryKey) category = asString(pathLookup(p, opts.categoryKey));
                else if (opts.categoryLiteral) category = String(opts.categoryLiteral);
                else category = '';
                var qty = opts.quantityKey ? asString(pathLookup(p, opts.quantityKey)) : '';
                var price = opts.unitPriceKey ? asString(pathLookup(p, opts.unitPriceKey)) : '';
                var total = computeTotal(qty, price);

                var evParts = [], evarParts = [];
                var evRules = opts.events || [];
                for (var j = 0; j < evRules.length; j++) {
                    var r = evRules[j];
                    if (!r.target || !conditionMatches(r.condition, p)) continue;
                    var v = rowValue(r, p);
                    if (!v) { evParts.push(r.target); }
                    else { evParts.push(r.target + '=' + sanProd(r.isBoolean ? coerceBool(v) : v)); }
                }
                var evRules2 = opts.evars || [];
                for (var k = 0; k < evRules2.length; k++) {
                    var rv = evRules2[k];
                    if (!rv.target || !conditionMatches(rv.condition, p)) continue;
                    var vv = rowValue(rv, p);
                    if (!vv) continue;
                    evarParts.push(rv.target + '=' + sanProd(vv));
                }

                slices.push(sanProd(category) + ';' + sanProd(id) + ';' + sanProd(qty) + ';' + sanProd(total) + ';' + evParts.join('|') + ';' + evarParts.join('|'));
            }
            var newProducts = slices.join(',');

            event.contextdata = event.contextdata || {};
            var existing = event.contextdata['&&products'] || '';
            var resetMode = opts.reset === false ? 'append' : 'reset';
            if (resetMode === 'append' && existing && newProducts) {
                event.contextdata['&&products'] = existing + ',' + newProducts;
            } else if (resetMode === 'append' && existing) {
                event.contextdata['&&products'] = existing;
            } else if (newProducts) {
                event.contextdata['&&products'] = newProducts;
            }
        }
        """)

        ctx.exception = nil

        // No exceptionHandler — JSC stores exceptions on ctx.exception by default,
        // which is what evaluateRule/evaluateMacro check after each evaluation.

        return ctx
    }
}
