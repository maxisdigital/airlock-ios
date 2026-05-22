import AEPCore
import AEPServices
import JavaScriptCore

public class Airlock: NSObject, Extension {
    public let runtime: ExtensionRuntime
    public let name = "com.maxisdigital.airlock"
    public let friendlyName = "Airlock"
    public static let extensionVersion = "0.2.4"
    public let metadata: [String: String]? = nil

    private lazy var jsContext: JSContext = makeJSContext()

    /// Cache of recent track event data, keyed by event UUID string.
    /// Used to look up the original payload when a rules consequence fires.
    private var recentTrackEvents: [String: [String: Any]] = [:]
    private var recentTrackEventOrder: [String] = []
    private let maxCachedEvents = 50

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

    // MARK: - JSContext Lifecycle

    /// Creates a sandboxed JSContext. Called at initialisation and after a timeout reset.
    private func makeJSContext() -> JSContext {
        let ctx = JSContext()!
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
            Log.debug(label: self.friendlyName, "Uncaught JSContext exception: \(exception?.description ?? "unknown")")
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
        guard event.name != "Airlock Processed Track" else {
            Log.debug(label: friendlyName, "🚀 Airlock-enriched event dispatched")
            return
        }

        Log.debug(label: friendlyName, "🚀 Caching event — name: '\(event.name)', data keys: \(Array(event.data?.keys ?? [:].keys))")

        let eventID = event.id.uuidString
        let eventData = event.data

        queue.sync {
            // Cache the original event data so we can pass it to JS later
            self.recentTrackEvents[eventID] = eventData
            self.recentTrackEventOrder.append(eventID)

            // Evict the oldest entry if the cache is full
            if self.recentTrackEventOrder.count > self.maxCachedEvents {
                let oldestID = self.recentTrackEventOrder.removeFirst()
                self.recentTrackEvents.removeValue(forKey: oldestID)
            }
        }
    }

    // MARK: - Rules Engine Response Handling

    private func handleRulesEngineResponse(_ event: Event) {
        // Build the enriched event inside the lock (protects jsContext and event cache),
        // then dispatch outside it — avoiding a potential deadlock if the SDK ever
        // re-enters our listeners synchronously from within dispatch().
        let enrichedEvent: Event? = queue.sync {
            guard let consequence = event.data?["triggeredconsequence"] as? [String: Any] else {
                return nil
            }

            guard let type = consequence["type"] as? String else {
                Log.debug(label: self.friendlyName, "🚀 Consequence missing 'type' field")
                return nil
            }
            guard type == "evaluate-rules" else {
                Log.debug(label: self.friendlyName, "🚀 Skipping consequence of unrecognised type: \(type)")
                return nil
            }
            guard let detail = consequence["detail"] as? [String: Any] else {
                Log.debug(label: self.friendlyName, "🚀 Consequence 'detail' missing or not castable to [String: Any]")
                return nil
            }
            guard let script = detail["script"] as? String else {
                Log.debug(label: self.friendlyName, "🚀 Consequence detail missing 'script'. Detail keys: \(Array(detail.keys))")
                return nil
            }
            guard detail["enabled"] as? Bool != false else {
                Log.debug(label: self.friendlyName, "🚀 Consequence is disabled — skipping")
                return nil
            }

            // Look up the original track event data using the parent event ID.
            // If no cached data is found the triggering event was not a raw track call
            // (e.g. it was already an Airlock-enriched re-dispatch) — skip it to avoid double-processing.
            guard let parentID = event.parentID?.uuidString,
                  let eventData = self.recentTrackEvents[parentID] else {
                Log.debug(label: self.friendlyName, "🚀 No cached event data for parent ID — skipping (likely a re-dispatched enriched event)")
                return nil
            }
            self.recentTrackEvents.removeValue(forKey: parentID)
            if let index = self.recentTrackEventOrder.firstIndex(of: parentID) {
                self.recentTrackEventOrder.remove(at: index)
            }

            Log.debug(label: self.friendlyName, "🚀 Processing Airlock consequence (eventData keys: \(Array(eventData.keys)))")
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
            Log.debug(label: friendlyName, "🚀 JavaScript returned null/undefined — event suppressed")
            return nil
        }

        var resultData: [String: Any]
        switch outcome {
        case .success(var data):
            var cd = data["contextdata"] as? [String: Any] ?? [:]
            cd["airlock.status"] = "ok"
            data["contextdata"] = cd
            resultData = data
            Log.debug(label: friendlyName, "🚀 JavaScript evaluation succeeded — dispatching enriched event (\(originalType))")
        case .scriptError(var data, let errorMessage):
            var cd = data["contextdata"] as? [String: Any] ?? [:]
            cd["airlock.status"] = "error"
            cd["airlock.error"] = errorMessage
            data["contextdata"] = cd
            resultData = data
            Log.debug(label: friendlyName, "🚀 Script error — passing original event through (\(originalType))")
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

        Log.debug(label: friendlyName, "🚀 Injected sharedState keys: \(Array(context.keys).sorted())")
        ctx.setObject(context, forKeyedSubscript: "sharedState" as NSString)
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
            Log.warning(label: friendlyName, "🚀 JS evaluation timed out after \(jsEvaluationTimeout)s — resetting context")
            jsContext = makeJSContext()
            return nil
        }

        if let error = evaluationError {
            Log.warning(label: friendlyName, "🚀 JS evaluation error: \(error)")
            return .scriptError(eventData, errorMessage: error)
        }

        return evaluationResult.map { .success($0) }
    }
}
