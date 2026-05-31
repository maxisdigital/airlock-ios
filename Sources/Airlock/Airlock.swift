import AEPCore
import AEPServices
import JavaScriptCore

public class Airlock: NSObject, Extension {
    public let runtime: ExtensionRuntime
    public let name = "com.maxisdigital.airlock"
    public let friendlyName = "Airlock"
    public static let extensionVersion = "0.3.4"
    public let metadata: [String: String]? = nil

    private lazy var jsContext: JSContext = makeJSContext()

    /// Cache of recent track event data, keyed by event UUID string.
    /// Used to look up the original payload when a rules consequence fires.
    private var recentTrackEvents: [String: [String: Any]] = [:]
    private var recentTrackEventOrder: [String] = []
    private let maxCachedEvents = 50

    /// Extension-specific log level read from Launch configuration shared state.
    /// Only written inside `queue`; read by `log(_:_:)` which is also called inside `queue`.
    private var configuredLogLevel: LogLevel = .error

    /// Cached macro results — merged with lookup table results at event time.
    /// Only written inside `queue`.
    private var macroResults: [String: Any] = [:]

    /// Serial queue serialising all access to `jsContext` and the track event cache.
    /// AEPCore's EventHub delivers events one-at-a-time per extension, but an explicit
    /// queue makes the thread-safety contract self-documenting and safe against any
    /// future changes to SDK threading behaviour.
    private let queue = DispatchQueue(label: "com.maxisdigital.airlock")

    /// Maximum time (in seconds) allowed for a single JS script evaluation.
    private let jsEvaluationTimeout: TimeInterval = 2.0

    /// Concurrent queue for JS script execution. Concurrent so that a timed-out
    /// (stuck) evaluation does not block a fresh evaluation after context reset.
    private let evaluationQueue = DispatchQueue(
        label: "com.maxisdigital.airlock.evaluation",
        attributes: .concurrent
    )

    // MARK: - Logging

    /// Filters log output by the extension-specific `configuredLogLevel`.
    /// Uses `@autoclosure` so string interpolation is skipped when the message is filtered out.
    private func log(_ level: LogLevel, _ message: @autoclosure () -> String) {
        guard level.rawValue <= configuredLogLevel.rawValue else { return }
        switch level {
        case .error: Log.error(label: friendlyName, message())
        case .warning: Log.warning(label: friendlyName, message())
        default: Log.debug(label: friendlyName, message())
        }
    }

    private func parseLogLevel(_ value: String?) -> LogLevel {
        switch value {
        case "debug": return .debug
        case "warning": return .warning
        default: return .error
        }
    }

    // MARK: - JSContext Lifecycle

    /// Creates a sandboxed JSContext. Called at initialisation and after a timeout reset.
    private func makeJSContext() -> JSContext {
        let ctx = JSContext()! // swiftlint:disable:this force_unwrapping
        ctx.evaluateScript("""
        // ── Block constructor chain escape to Function ──
        // Must run BEFORE freezing Object.prototype (can't modify a frozen object)
        Object.defineProperty(Object.prototype, 'constructor', {
            value: undefined, writable: false, configurable: false
        });

        // ── Freeze all built-in prototypes (prevents prototype pollution) ──
        // Must run BEFORE disabling Function/eval so Function.prototype is still reachable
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
        // Must run AFTER freezing prototypes (Function.prototype needs to be reachable above)
        var eval = undefined;
        var Function = undefined;
        var setTimeout = undefined;
        var setInterval = undefined;
        var setImmediate = undefined;
        """)

        // Clear any stale exception from sandbox setup
        ctx.exception = nil

        ctx.exceptionHandler = { [weak self] _, exception in
            guard let self = self else { return }
            Log.debug(label: self.friendlyName, "🚀 Uncaught JSContext exception: \(exception?.description ?? "unknown")")
        }

        return ctx
    }

    public required init(runtime: ExtensionRuntime) {
        self.runtime = runtime
        super.init()
    }

    public func onRegistered() {
        registerListener(
            type: EventType.rulesEngine,
            source: EventSource.responseContent,
            listener: handleRulesEngineResponse
        )

        registerListener(
            type: EventType.genericTrack,
            source: EventSource.requestContent,
            listener: handleGenericTrackRequest
        )

        registerListener(
            type: EventType.hub,
            source: EventSource.sharedState,
            listener: handleSharedStateChange
        )

        // Establish initial (empty) shared state so data element resolution
        // never gets nil before the first track event fires.
        createSharedState(data: [:], event: nil)
    }

    public func onUnregistered() {}

    public func readyForEvent(_ event: Event) -> Bool {
        let configState = getSharedState(
            extensionName: "com.adobe.module.configuration",
            event: event
        )
        return configState?.status == .set
    }

    // MARK: - Track Event Caching

    private func handleGenericTrackRequest(_ event: Event) {
        guard event.name != "Airlock Processed Track",
              event.name != "Airlock Lookup Event" else { return }

        let eventID = event.id.uuidString
        let eventData = event.data

        let lookupEvent: Event? = queue.sync {
            self.log(.debug, "🚀 Caching event — name: '\(event.name)', data keys: \(Array(event.data?.keys ?? [:].keys))")

            // Cache the original event data so we can pass it to JS later
            self.recentTrackEvents[eventID] = eventData
            self.recentTrackEventOrder.append(eventID)

            // Evict the oldest entry if the cache is full
            if self.recentTrackEventOrder.count > self.maxCachedEvents {
                let oldestID = self.recentTrackEventOrder.removeFirst()
                self.recentTrackEvents.removeValue(forKey: oldestID)
            }

            // Resolve lookup tables and publish shared state.
            // Then dispatch a forwarding event so downstream rules can
            // resolve data elements against the freshly-published state.
            guard let eventData = eventData,
                  self.resolveLookupTables(eventData: eventData, for: event) else {
                return nil
            }

            let originalType = eventData.keys.contains("action") ? "trackAction" : "trackState"
            var forwardData = eventData
            var contextdata = forwardData["contextdata"] as? [String: Any] ?? [:]
            contextdata["airlock"] = Self.extensionVersion
            contextdata["airlock_type"] = originalType
            forwardData["contextdata"] = contextdata

            return Event(
                name: "Airlock Lookup Event",
                type: EventType.genericTrack,
                source: EventSource.requestContent,
                data: forwardData
            )
        }

        if let lookupEvent {
            dispatch(event: lookupEvent)
        }
    }

    // MARK: - Rules Engine Response Handling

    private func handleRulesEngineResponse(_ event: Event) {
        // Build the enriched event inside the lock (protects jsContext and event cache),
        // then dispatch outside it — avoiding a potential deadlock if the SDK ever
        // re-enters our listeners synchronously from within dispatch().
        let enrichedEvent: Event? = queue.sync {
            // Read Airlock configuration from Launch shared state
            let config = self.getSharedState(
                extensionName: "com.adobe.module.configuration",
                event: event
            )?.value
            self.configuredLogLevel = self.parseLogLevel(config?["airlock.logLevel"] as? String)

            guard config?["airlock.enabled"] as? Bool != false else {
                self.log(.debug, "🚀 Airlock is disabled — skipping rule evaluation")
                return nil
            }

            guard let consequence = event.data?["triggeredconsequence"] as? [String: Any] else {
                return nil
            }

            guard let type = consequence["type"] as? String else {
                self.log(.debug, "🚀 Consequence missing 'type' field")
                return nil
            }
            guard type == "evaluate-rules" else {
                self.log(.debug, "🚀 Skipping consequence of unrecognised type: \(type)")
                return nil
            }
            guard let detail = consequence["detail"] as? [String: Any] else {
                self.log(.debug, "🚀 Consequence 'detail' missing or not castable to [String: Any]")
                return nil
            }
            guard let script = detail["script"] as? String else {
                self.log(.debug, "🚀 Consequence detail missing 'script'. Detail keys: \(Array(detail.keys))")
                return nil
            }
            guard detail["enabled"] as? Bool != false else {
                self.log(.debug, "🚀 Consequence is disabled — skipping")
                return nil
            }

            // Look up the original track event data using the parent event ID.
            // If no cached data is found the triggering event was not a raw track call
            // (e.g. it was already an Airlock-enriched re-dispatch) — skip it to avoid double-processing.
            guard let parentID = event.parentID?.uuidString,
                  let eventData = self.recentTrackEvents[parentID] else {
                self.log(.debug, "🚀 No cached event data for parent ID — skipping (likely a re-dispatched enriched event)")
                return nil
            }
            self.recentTrackEvents.removeValue(forKey: parentID)
            if let index = self.recentTrackEventOrder.firstIndex(of: parentID) {
                self.recentTrackEventOrder.remove(at: index)
            }

            self.log(.debug, "🚀 Processing Airlock consequence (eventData keys: \(Array(eventData.keys)))")
            return self.buildEnrichedEvent(script: script, eventData: eventData, event: event)
        }

        if let enrichedEvent {
            dispatch(event: enrichedEvent)
        }
    }

    /// Evaluates the JS rule and returns the enriched Event to dispatch, or nil to suppress.
    /// Must only be called from within `queue`.
    private func buildEnrichedEvent(script: String, eventData: [String: Any], event: Event) -> Event? {
        let ctx = jsContext
        injectSharedState(into: ctx, for: event)

        // Determine original event type from cached data
        let originalType = eventData.keys.contains("action") ? "trackAction" : "trackState"

        // Inject Airlock metadata into event data before JS evaluation
        var enrichedEventData = eventData
        var contextdata = enrichedEventData["contextdata"] as? [String: Any] ?? [:]
        contextdata["airlock"] = Self.extensionVersion
        contextdata["airlock_type"] = originalType
        enrichedEventData["contextdata"] = contextdata

        guard let outcome = evaluate(script: script, eventData: enrichedEventData, context: ctx) else {
            log(.debug, "🚀 JavaScript returned null/undefined — event suppressed")
            return nil
        }

        var resultData: [String: Any]
        switch outcome {
        case .success(var data):
            var cd = data["contextdata"] as? [String: Any] ?? [:]
            cd["airlock.status"] = "ok"
            data["contextdata"] = cd
            resultData = data
            log(.debug, "🚀 JavaScript evaluation succeeded — dispatching enriched event (\(originalType))")
        case .scriptError(var data, let errorMessage):
            var cd = data["contextdata"] as? [String: Any] ?? [:]
            cd["airlock.status"] = "error"
            cd["airlock.error"] = errorMessage
            data["contextdata"] = cd
            resultData = data
            log(.debug, "🚀 Script error — passing original event through (\(originalType))")
        }

        return Event(
            name: "Airlock Processed Track",
            type: EventType.genericTrack,
            source: EventSource.requestContent,
            data: resultData
        )
    }

    // MARK: - Shared State Injection

    /// Reads shared state from all registered extensions and injects it into the JS context
    /// as a `sharedState` object keyed by lowercased friendly name.
    private func injectSharedState(into ctx: JSContext, for event: Event) {
        var context: [String: Any] = [:]

        guard let hubValue = getSharedState(
            extensionName: "com.adobe.module.eventhub",
            event: event
        )?.value,
              let hubState = hubValue["extensions"] as? [String: [String: Any]] else {
            ctx.setObject(context, forKeyedSubscript: "sharedState" as NSString)
            return
        }

        for (extensionName, metadata) in hubState {
            guard extensionName != name else { continue }
            let friendly = (metadata["friendlyName"] as? String) ?? extensionName
            let jsKey = friendly.replacingOccurrences(of: " ", with: "").lowercased()
            if let state = getSharedState(extensionName: extensionName, event: event)?.value {
                context[jsKey] = state
            }
        }

        log(.debug, "🚀 Injected sharedState keys: \(Array(context.keys).sorted())")
        ctx.setObject(context, forKeyedSubscript: "sharedState" as NSString)
    }

    // MARK: - Macro Resolution

    /// Triggered when any extension's shared state changes.
    /// Re-evaluates macro scripts when the configuration updates.
    private func handleSharedStateChange(_ event: Event) {
        let owner = event.data?["stateowner"] as? String
        Log.debug(label: friendlyName, "🚀 Shared state change — owner: \(owner ?? "nil")")
        guard owner == "com.adobe.module.configuration" else { return }

        queue.sync {
            self.resolveMacros(for: event)
        }
    }

    /// Reads macro scripts from Launch configuration, evaluates each with `sharedState`,
    /// and publishes the results to Airlock's own shared state.
    /// Must only be called from within `queue`.
    private func resolveMacros(for event: Event) {
        let config = getSharedState(
            extensionName: "com.adobe.module.configuration",
            event: event
        )?.value

        let airlockKeys = config?.keys.filter { $0.hasPrefix("airlock.") }.sorted() ?? []
        Log.debug(label: friendlyName, "🚀 Config airlock keys: \(airlockKeys)")

        self.configuredLogLevel = self.parseLogLevel(config?["airlock.logLevel"] as? String)
        Log.debug(label: friendlyName, "🚀 Log level set to: \(configuredLogLevel)")

        let rawMacros = config?["airlock.macros"]
        Log.debug(label: friendlyName, "🚀 airlock.macros — type: \(rawMacros.map { "\(type(of: $0))" } ?? "nil"), value: \(rawMacros.map { "\($0)" } ?? "nil")")

        guard let scripts = config?["airlock.macros"] as? [String: String],
              !scripts.isEmpty else {
            Log.debug(label: friendlyName, "🚀 No macro scripts found (cast to [String: String] failed or empty)")
            return
        }

        Log.debug(label: friendlyName, "🚀 Found \(scripts.count) macro(s): \(Array(scripts.keys).sorted())")

        let ctx = jsContext
        injectSharedState(into: ctx, for: event)

        var results: [String: Any] = [:]
        for name in scripts.keys.sorted() {
            let script = scripts[name]! // swiftlint:disable:this force_unwrapping
            Log.debug(label: friendlyName, "🚀 Evaluating macro '\(name)': \(script.prefix(80))")
            if let value = evaluateMacroScript(script, context: ctx) {
                results[name] = value
                Log.debug(label: friendlyName, "🚀 Macro '\(name)' → \(value)")
            } else {
                Log.warning(label: friendlyName, "🚀 Macro '\(name)' returned nil or failed")
            }
        }

        guard !results.isEmpty else {
            Log.debug(label: friendlyName, "🚀 No macro results to publish")
            return
        }

        macroResults = results
        createSharedState(data: results, event: event)
        Log.debug(label: friendlyName, "🚀 Published Airlock shared state: \(results)")
    }

    // MARK: - Lookup Table Resolution

    /// Evaluates all configured lookup tables against event data and publishes
    /// the results to Airlock's shared state (merged with macro results).
    /// Returns `true` if lookup tables were configured and resolved.
    /// Must only be called from within `queue`.
    @discardableResult
    private func resolveLookupTables(eventData: [String: Any], for event: Event) -> Bool {
        let config = getSharedState(
            extensionName: "com.adobe.module.configuration",
            event: event
        )?.value

        guard let tables = config?["airlock.lookupTables"] as? [String: [String: Any]],
              !tables.isEmpty else {
            return false
        }

        log(.debug, "🚀 Resolving \(tables.count) lookup table(s): \(Array(tables.keys).sorted())")

        var results = macroResults
        for name in tables.keys.sorted() {
            guard let table = tables[name],
                  let sourcePath = table["sourcePath"] as? String,
                  let rows = table["rows"] as? [[String: String]] else {
                log(.warning, "🚀 Lookup table '\(name)' has invalid configuration — skipping")
                continue
            }

            let sourceValue = resolveValueAtPath(sourcePath, in: eventData)
            log(.debug, "🚀 Lookup '\(name)': source path '\(sourcePath)' → '\(sourceValue ?? "nil")'")

            guard let sourceValue else {
                log(.debug, "🚀 Lookup '\(name)': source value is nil — result is empty string")
                results[name] = ""
                continue
            }

            let matched = matchLookupRows(sourceValue: sourceValue, rows: rows)
            results[name] = matched
            log(.debug, "🚀 Lookup '\(name)': '\(sourceValue)' → '\(matched)'")
        }

        createSharedState(data: results, event: event)
        log(.debug, "🚀 Published shared state with lookup results: \(results)")
        return true
    }

    /// Resolves a dot-notation path against a nested dictionary.
    /// e.g. "contextdata.screen_name" navigates eventData["contextdata"]["screen_name"]
    private func resolveValueAtPath(_ path: String, in data: [String: Any]) -> String? {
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
    /// Order: exact matches first, then globs in definition order, `*` last.
    /// Returns the matched value or empty string if no match.
    private func matchLookupRows(sourceValue: String, rows: [[String: String]]) -> String {
        var wildcardValue: String?
        var globRows: [(key: String, value: String)] = []

        // First pass: check exact matches, collect globs and wildcard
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

        // Second pass: globs in definition order
        for glob in globRows {
            if globMatch(pattern: glob.key, string: sourceValue) {
                return glob.value
            }
        }

        // Fallback: wildcard or empty string
        return wildcardValue ?? ""
    }

    /// Simple glob matching supporting `*` (any characters) and `?` (single character).
    private func globMatch(pattern: String, string: String) -> Bool {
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

    /// Evaluates a macro script with `sharedState` only (no `event` parameter).
    /// Returns the resolved value or nil on error/timeout.
    /// Must only be called from within `queue`.
    private func evaluateMacroScript(_ script: String, context ctx: JSContext) -> Any? {
        ctx.exception = nil
        let wrappedScript = "(function(sharedState) { \(script) })(sharedState);"

        var result: Any?
        var evaluationError: String?
        let group = DispatchGroup()
        group.enter()

        evaluationQueue.async {
            let jsResult = ctx.evaluateScript(wrappedScript)
            if let exception = ctx.exception {
                evaluationError = exception.description
                ctx.exception = nil
            } else if let value = jsResult, !value.isNull, !value.isUndefined {
                if value.isBoolean {
                    result = value.toBool()
                } else if value.isNumber {
                    result = value.toNumber()
                } else if value.isString {
                    result = value.toString()
                } else if let dict = value.toDictionary() {
                    result = dict
                } else if let arr = value.toArray() {
                    result = arr
                }
            }
            group.leave()
        }

        if group.wait(timeout: .now() + jsEvaluationTimeout) == .timedOut {
            log(.warning, "🚀 Macro script timed out after \(jsEvaluationTimeout)s — resetting context")
            jsContext = makeJSContext()
            return nil
        }

        if let error = evaluationError {
            log(.warning, "🚀 Macro script error: \(error)")
            return nil
        }

        return result
    }

    // MARK: - JavaScript Evaluation

    private enum JSEvaluationOutcome {
        /// Script ran and returned a result dictionary.
        case success([String: Any])
        /// Script threw an exception; original event data is passed through unchanged.
        case scriptError([String: Any], errorMessage: String)
    }

    private func evaluate(script: String, eventData: [String: Any], context ctx: JSContext) -> JSEvaluationOutcome? {
        ctx.setObject(eventData, forKeyedSubscript: "event" as NSString)
        ctx.exception = nil

        let wrappedScript = "(function(event, sharedState) { \(script) })(event, sharedState);"

        var evaluationResult: [String: Any]?
        var evaluationError: String?
        let group = DispatchGroup()
        group.enter()

        evaluationQueue.async {
            let jsResult = ctx.evaluateScript(wrappedScript)
            if let exception = ctx.exception {
                evaluationError = exception.description
                ctx.exception = nil
            } else {
                evaluationResult = jsResult?.toDictionary() as? [String: Any]
            }
            group.leave()
        }

        if group.wait(timeout: .now() + jsEvaluationTimeout) == .timedOut {
            log(.warning, "🚀 JS evaluation timed out after \(jsEvaluationTimeout)s — resetting context")
            jsContext = makeJSContext()
            return nil
        }

        if let error = evaluationError {
            log(.warning, "🚀 JS evaluation error: \(error)")
            return .scriptError(eventData, errorMessage: error)
        }

        return evaluationResult.map { .success($0) }
    }
}
