import AEPCore
import AEPServices
import Foundation

public class Airlock: NSObject, Extension {
    public let runtime: ExtensionRuntime
    public let name = "com.maxisdigital.airlock"
    public let friendlyName = "Airlock"
    public static let extensionVersion = "0.3.17"
    public let metadata: [String: String]? = nil

    private let scriptEngine = ScriptEngine()
    private var eventCache = EventCache()

    /// Extension-specific log level read from Launch configuration shared state.
    /// Only written inside `queue`; read by `log(_:_:)` which is also called inside `queue`.
    private var configuredLogLevel: LogLevel = .error

    /// Cached macro results — merged with lookup table and accumulator results at event time.
    /// Only written inside `queue`.
    private var macroResults: [String: Any] = [:]

    /// Per-accumulator running state, keyed by accumulator name.
    /// Only written inside `queue`.
    private var accumulatorStates: [String: AccumulatorEngine.AccumulatorState] = [:]
    /// Last successfully evaluated value per derived metric, keyed by metric name.
    /// Used for filter-mismatch retention: a metric with a filter that doesn't
    /// match the current event keeps its previous value in both contextdata and
    /// shared state. Session-scoped — wiped on extension re-registration.
    private var derivedMetricLastValues: [String: Any] = [:]

    /// UserDefaults key prefix for persisted accumulators.
    private static let accumulatorPrefix = "com.maxisdigital.airlock.accumulator."

    /// Sentinel name for events Airlock dispatches. The GENERIC_TRACK listener
    /// skips caching any event with this name, which — together with the cache's
    /// consume-on-read semantics — prevents re-dispatch loops: a processed event
    /// is never cached, so the rules engine can never find a payload for it.
    private static let processedEventName = "Airlock Processed Track"

    /// Contextdata keys Airlock writes itself or that have wire-format meaning
    /// in Adobe Analytics. A derived metric using one of these names would
    /// either be silently overwritten downstream (airlock / airlock_type) or
    /// — more dangerously — forge a serialised-events / products string the
    /// dispatcher reads verbatim. Reject these at resolution time.
    private static let reservedDerivedMetricNames: Set<String> = [
        "airlock", "airlock_type", "airlock.status", "airlock.error",
        "&&events", "&&products"
    ]

    /// Serial queue serialising all access to `scriptEngine` and the event cache.
    /// AEPCore's EventHub delivers events one-at-a-time per extension, but an explicit
    /// queue makes the thread-safety contract self-documenting and safe against any
    /// future changes to SDK threading behaviour.
    private let queue = DispatchQueue(label: "com.maxisdigital.airlock")

    // MARK: - Logging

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

    // MARK: - Extension Lifecycle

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

        loadPersistedAccumulators()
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
        guard event.name != Self.processedEventName else { return }

        queue.sync {
            self.log(.debug, "🚀 Caching event — name: '\(event.name)', data keys: \(Array(event.data?.keys ?? [:].keys))")

            guard var eventData = event.data else { return }
            var contextdata = eventData["contextdata"] as? [String: Any] ?? [:]

            var results = self.macroResults
            self.mergeLookupTableResults(into: &results, eventData: eventData, for: event)
            self.mergeAccumulatorResults(into: &results, eventData: eventData, for: event)
            // Derived metrics inject into both shared state results AND the
            // event's contextdata, so the value flows through to any downstream
            // dispatched event without needing a Rule B / Attach Data step.
            self.resolveDerivedMetrics(into: &results, contextdata: &contextdata, eventData: eventData, for: event)

            if !contextdata.isEmpty {
                eventData["contextdata"] = contextdata
            }
            self.eventCache.store(id: event.id.uuidString, data: eventData)
            self.createSharedState(data: results, event: event)
        }
    }

    // MARK: - Rules Engine Response Handling

    private func handleRulesEngineResponse(_ event: Event) {
        let enrichedEvent: Event? = queue.sync {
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
            guard type == "evaluate-rules" || type == "reset-accumulators" || type == "set-serialized-events" || type == "build-product-string" else {
                self.log(.debug, "🚀 Skipping consequence of unrecognised type: \(type)")
                return nil
            }
            guard let detail = consequence["detail"] as? [String: Any] else {
                self.log(.debug, "🚀 Consequence 'detail' missing or not castable to [String: Any]")
                return nil
            }
            if type == "reset-accumulators" {
                self.handleResetAccumulators(detail: detail, event: event)
                return nil
            }
            if type == "set-serialized-events" {
                return self.handleSetSerializedEvents(detail: detail, event: event)
            }
            if type == "build-product-string" {
                return self.handleBuildProductString(detail: detail, event: event)
            }

            guard let script = detail["script"] as? String else {
                self.log(.debug, "🚀 Consequence detail missing 'script'. Detail keys: \(Array(detail.keys))")
                return nil
            }
            guard detail["enabled"] as? Bool != false else {
                self.log(.debug, "🚀 Consequence is disabled — skipping")
                return nil
            }

            guard let parentID = event.parentID?.uuidString,
                  let eventData = self.eventCache.consume(id: parentID) else {
                self.log(.debug, "🚀 No cached event data for parent ID — skipping (likely a re-dispatched enriched event)")
                return nil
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
        let sharedState = collectSharedState(for: event)
        let originalType = eventData.keys.contains("action") ? "trackAction" : "trackState"

        var enrichedEventData = eventData
        var contextdata = enrichedEventData["contextdata"] as? [String: Any] ?? [:]
        contextdata["airlock"] = Self.extensionVersion
        contextdata["airlock_type"] = originalType
        enrichedEventData["contextdata"] = contextdata

        let outcome = scriptEngine.evaluateRule(
            script: script,
            eventData: enrichedEventData,
            sharedState: sharedState
        )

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
        case .timedOut:
            log(.warning, "🚀 JS evaluation timed out — event suppressed, context reset")
            return nil
        case nil:
            log(.debug, "🚀 JavaScript returned null/undefined — event suppressed")
            return nil
        }

        return Event(
            name: Self.processedEventName,
            type: EventType.genericTrack,
            source: EventSource.requestContent,
            data: resultData
        )
    }

    // MARK: - Shared State

    /// Collects shared state from all registered extensions into a dictionary
    /// keyed by lowercased friendly name (for JS injection).
    private func collectSharedState(for event: Event) -> [String: Any] {
        var context: [String: Any] = [:]

        guard let hubValue = getSharedState(
            extensionName: "com.adobe.module.eventhub",
            event: event
        )?.value,
              let hubState = hubValue["extensions"] as? [String: [String: Any]] else {
            return context
        }

        for (extensionName, metadata) in hubState {
            guard extensionName != name else { continue }
            let friendly = (metadata["friendlyName"] as? String) ?? extensionName
            let jsKey = friendly.replacingOccurrences(of: " ", with: "").lowercased()
            if let state = getSharedState(extensionName: extensionName, event: event)?.value {
                context[jsKey] = state
            }
        }

        log(.debug, "🚀 Collected sharedState keys: \(Array(context.keys).sorted())")
        return context
    }

    // MARK: - Macro Resolution

    private func handleSharedStateChange(_ event: Event) {
        let owner = event.data?["stateowner"] as? String
        Log.debug(label: friendlyName, "🚀 Shared state change — owner: \(owner ?? "nil")")
        guard owner == "com.adobe.module.configuration" else { return }

        queue.sync {
            self.resolveMacros(for: event)
        }
    }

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

        let sharedState = collectSharedState(for: event)

        var results: [String: Any] = [:]
        for name in scripts.keys.sorted() {
            let script = scripts[name]! // swiftlint:disable:this force_unwrapping
            Log.debug(label: friendlyName, "🚀 Evaluating macro '\(name)': \(script.prefix(80))")
            switch scriptEngine.evaluateMacro(script: script, sharedState: sharedState) {
            case .success(let value):
                results[name] = value
                Log.debug(label: friendlyName, "🚀 Macro '\(name)' → \(value)")
            case .timedOut:
                Log.warning(label: friendlyName, "🚀 Macro '\(name)' timed out — context reset")
            case .empty:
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

    /// Must only be called from within `queue`.
    private func mergeLookupTableResults(into results: inout [String: Any], eventData: [String: Any], for event: Event) {
        let config = getSharedState(
            extensionName: "com.adobe.module.configuration",
            event: event
        )?.value

        guard let tables = config?["airlock.lookupTables"] as? [String: [String: Any]],
              !tables.isEmpty else {
            return
        }

        log(.debug, "🚀 Resolving \(tables.count) lookup table(s): \(Array(tables.keys).sorted())")

        for name in tables.keys.sorted() {
            guard let table = tables[name],
                  let sourcePath = table["sourcePath"] as? String,
                  let rows = table["rows"] as? [[String: String]] else {
                log(.warning, "🚀 Lookup table '\(name)' has invalid configuration — skipping")
                continue
            }

            let sourceValue = LookupEngine.resolveValueAtPath(sourcePath, in: eventData)
            log(.debug, "🚀 Lookup '\(name)': source path '\(sourcePath)' → '\(sourceValue ?? "nil")'")

            guard let sourceValue else {
                log(.debug, "🚀 Lookup '\(name)': source value is nil — result is empty string")
                results[name] = ""
                continue
            }

            let matched = LookupEngine.matchLookupRows(sourceValue: sourceValue, rows: rows)
            results[name] = matched
            log(.debug, "🚀 Lookup '\(name)': '\(sourceValue)' → '\(matched)'")
        }
    }

    // MARK: - Accumulator Resolution

    /// Must only be called from within `queue`.
    private func mergeAccumulatorResults(into results: inout [String: Any], eventData: [String: Any], for event: Event) {
        let config = getSharedState(
            extensionName: "com.adobe.module.configuration",
            event: event
        )?.value

        guard let accumulators = config?["airlock.accumulators"] as? [String: [String: Any]],
              !accumulators.isEmpty else {
            return
        }

        log(.debug, "🚀 Resolving \(accumulators.count) accumulator(s): \(Array(accumulators.keys).sorted())")

        for name in accumulators.keys.sorted() {
            guard let dict = accumulators[name],
                  let accConfig = AccumulatorEngine.parseConfig(dict) else {
                log(.warning, "🚀 Accumulator '\(name)' has invalid configuration — skipping")
                continue
            }

            let currentState = accumulatorStates[name] ?? AccumulatorEngine.AccumulatorState()
            let newState = AccumulatorEngine.update(state: currentState, config: accConfig, eventData: eventData)
            accumulatorStates[name] = newState

            if accConfig.persistence == "user" {
                let key = Self.accumulatorPrefix + name
                UserDefaults.standard.set(AccumulatorEngine.serialize(state: newState), forKey: key)
            }

            let output = AccumulatorEngine.outputValue(state: newState, mode: accConfig.mode, delimiter: accConfig.delimiter)
            results[name] = output
            log(.debug, "🚀 Accumulator '\(name)' (\(accConfig.mode)): → '\(output)'")
        }
    }

    /// Loads persisted accumulator states from UserDefaults on startup.
    private func loadPersistedAccumulators() {
        let allKeys = UserDefaults.standard.dictionaryRepresentation().keys
        for key in allKeys where key.hasPrefix(Self.accumulatorPrefix) {
            let name = String(key.dropFirst(Self.accumulatorPrefix.count))
            if let dict = UserDefaults.standard.dictionary(forKey: key) {
                accumulatorStates[name] = AccumulatorEngine.deserialize(dict)
                Log.debug(label: friendlyName, "🚀 Loaded persisted accumulator '\(name)'")
            }
        }
    }

    // MARK: - Derived Metric Resolution

    /// Evaluates each configured derived metric against the current event,
    /// writing the result to BOTH `results` (the dict that becomes Airlock's
    /// shared state) AND `contextdata` (which is baked into the cached event
    /// so it appears on any downstream dispatched event without a Rule B).
    ///
    /// Behaviour:
    /// - No filter, or filter matches → evaluate the script.
    /// - Script succeeds → write value, update lastValues.
    /// - Script errors or times out → skip (no contextdata write, no shared
    ///   state update). Fail-open: one metric's failure can't block others.
    /// - Filter set and doesn't match → retain the last successfully published
    ///   value (if any) so downstream consumers see stable data across events.
    ///
    /// Must only be called from within `queue`.
    private func resolveDerivedMetrics(
        into results: inout [String: Any],
        contextdata: inout [String: Any],
        eventData: [String: Any],
        for event: Event
    ) {
        let config = getSharedState(
            extensionName: "com.adobe.module.configuration",
            event: event
        )?.value

        // Cast the outer map loosely so one malformed entry doesn't drop every
        // metric. parseConfig already rejects individual entries that aren't
        // dictionaries / are missing the required script — same per-entry
        // tolerance shape AccumulatorEngine uses.
        guard let metrics = config?["airlock.derivedMetrics"] as? [String: Any],
              !metrics.isEmpty else {
            return
        }

        log(.debug, "🚀 Resolving \(metrics.count) derived metric(s): \(Array(metrics.keys).sorted())")

        // Assemble the sharedState the metric scripts see. collectSharedState
        // gives us the latest published view of every other extension; we
        // overlay `results` so this event's just-computed lookup/accumulator
        // outputs are visible (they haven't been published yet this turn).
        // The overlay is refreshed after each iteration so later metrics in
        // alphabetical order can reference earlier ones via sharedState.airlock.
        var sharedState = collectSharedState(for: event)
        sharedState["airlock"] = results

        for name in metrics.keys.sorted() {
            // Reject names that would shadow keys Airlock writes elsewhere in the
            // pipeline (version stamp, dispatcher type, &&events / &&products).
            // Without this guard a metric named "&&events" could forge a serialised
            // events string that gets dispatched verbatim.
            if Self.reservedDerivedMetricNames.contains(name) {
                log(.warning, "🚀 Derived metric '\(name)' uses a reserved key — skipping. Reserved: \(Self.reservedDerivedMetricNames.sorted())")
                continue
            }

            guard let dict = metrics[name] as? [String: Any],
                  let metricConfig = DerivedMetricEngine.parseConfig(dict) else {
                log(.warning, "🚀 Derived metric '\(name)' has invalid configuration — skipping")
                continue
            }

            let resolvedValue: Any?
            if DerivedMetricEngine.matches(filter: metricConfig.filter, eventData: eventData) {
                let outcome = scriptEngine.evaluateDerivedMetric(
                    script: metricConfig.script,
                    eventData: eventData,
                    sharedState: sharedState
                )
                switch outcome {
                case .success(let value):
                    derivedMetricLastValues[name] = value
                    resolvedValue = value
                case .empty:
                    log(.debug, "🚀 Derived metric '\(name)' returned empty / errored — skipping this event")
                    resolvedValue = nil
                case .timedOut:
                    log(.warning, "🚀 Derived metric '\(name)' timed out — skipping this event")
                    resolvedValue = nil
                }
            } else {
                // Filter mismatch — retain last value if we have one. If never
                // evaluated, just don't write anything for this event.
                resolvedValue = derivedMetricLastValues[name]
            }

            if let value = resolvedValue {
                results[name] = value
                contextdata[name] = value
                // Refresh the overlay so the NEXT metric in the alphabetical loop
                // can read this one via sharedState.airlock.<name>. Without this,
                // the snapshot taken before the loop is stale for the rest of the
                // iterations.
                sharedState["airlock"] = results
                log(.debug, "🚀 Derived metric '\(name)' → \(value)")
            }
        }
    }

    // MARK: - Set Serialized Events

    /// Action handler for `set-serialized-events`. Resolves each event config
    /// (contextdata key / UUID / ECID / literal) against the parent track event,
    /// merges with any existing `&&events` value already on the event, and
    /// returns the enriched event for dispatch. Returns nil if the parent
    /// event data can't be located.
    ///
    /// Must only be called from within `queue`.
    private func handleSetSerializedEvents(detail: [String: Any], event: Event) -> Event? {
        // Honour the same `enabled` flag the evaluate-rules branch checks, so
        // authors can pause an action from the rules JSON without rebuilding
        // the library.
        guard detail["enabled"] as? Bool != false else {
            log(.debug, "🚀 Set Serialized Events: consequence disabled — skipping")
            return nil
        }

        guard let configs = detail["events"] as? [[String: Any]], !configs.isEmpty else {
            log(.debug, "🚀 Set Serialized Events: no event configs in detail")
            return nil
        }

        guard let parentID = event.parentID?.uuidString,
              let eventData = eventCache.consume(id: parentID) else {
            log(.debug, "🚀 Set Serialized Events: no cached event data for parent — skipping")
            return nil
        }

        let originalType = eventData.keys.contains("action") ? "trackAction" : "trackState"
        var contextdata = eventData["contextdata"] as? [String: Any] ?? [:]

        // The enrichment pipeline (lookup tables + accumulators) was already run
        // and its shared state published by handleGenericTrackRequest when the
        // parent track event arrived. Don't re-run it here — accumulator updates
        // are not idempotent and would double-increment counts/sums per dispatch.

        // Resolve each row into an EventEntry (or skip per the fallback policy).
        var newEntries: [EventSerializerEngine.EventEntry] = []
        for config in configs {
            if let entry = resolveSerializedEventConfig(config, eventData: eventData, event: event) {
                newEntries.append(entry)
            }
        }

        // Merge with any existing &&events the app code or upstream rules set.
        let existing = (contextdata["&&events"] as? String) ?? ""
        let merged = EventSerializerEngine.mergeIntoString(existing: existing, newEntries: newEntries)

        // Only write &&events if we actually produced something — otherwise we'd
        // pollute the dispatched event with an empty key that downstream Analytics
        // processing may treat as an explicit "clear all events" signal.
        if !merged.isEmpty {
            contextdata["&&events"] = merged
        }
        contextdata["airlock"] = Self.extensionVersion
        contextdata["airlock_type"] = originalType

        var resultData = eventData
        resultData["contextdata"] = contextdata

        log(.debug, "🚀 Set Serialized Events: dispatching with &&events='\(merged)'")
        return Event(
            name: Self.processedEventName,
            type: EventType.genericTrack,
            source: EventSource.requestContent,
            data: resultData
        )
    }

    /// Resolves a single event-row config from the action detail into an
    /// EventEntry, or returns nil to indicate the row was skipped (either
    /// because the name is missing or the missing-ID fallback says skip).
    private func resolveSerializedEventConfig(
        _ config: [String: Any],
        eventData: [String: Any],
        event: Event
    ) -> EventSerializerEngine.EventEntry? {
        guard let name = config["name"] as? String, !name.isEmpty else {
            log(.debug, "🚀 Set Serialized Events: row with empty/missing event name — skipping")
            return nil
        }

        let idSource = config["idSource"] as? [String: Any]
        let valueSource = config["valueSource"] as? [String: Any]
        let fallback = (config["missingIdFallback"] as? String) ?? "skip"

        var resolvedID: String? = nil
        if let source = idSource {
            resolvedID = resolveSerializedSource(source, eventData: eventData, event: event)
            if resolvedID == nil || resolvedID?.isEmpty == true {
                switch fallback {
                case "fireWithout":
                    resolvedID = nil
                case "autoUuid":
                    resolvedID = EventSerializerEngine.generateSerialID()
                default: // "skip"
                    log(.debug, "🚀 Set Serialized Events: '\(name)' has unresolved id — skipping per fallback")
                    return nil
                }
            }
        }

        let resolvedValue = valueSource.flatMap {
            resolveSerializedSource($0, eventData: eventData, event: event)
        }

        return EventSerializerEngine.EventEntry(name: name, serialID: resolvedID, value: resolvedValue)
    }

    /// Resolves an `{ type, value }` source descriptor into a string, or nil
    /// if it can't be resolved. Recognised types:
    /// - `contextdataKey` — dot-notation path into the event's data
    /// - `uuid` — generates a fresh 20-char alphanumeric serial ID per call
    ///   (Adobe's serialisation IDs are capped at 20 bytes alphanumeric, so
    ///   we use a ms-epoch + random-suffix scheme rather than a real UUID).
    ///   The enum value stays as `uuid` for back-compat with saved configs.
    /// - `ecid` — reads `mid` from the Identity extension's shared state
    /// - `literal` — uses `value` verbatim. Data-element tokens (`{%%name%%}`)
    ///   are pre-resolved by Launch's rules engine before this code runs, so
    ///   they look like literals from here.
    private func resolveSerializedSource(
        _ source: [String: Any],
        eventData: [String: Any],
        event: Event
    ) -> String? {
        guard let type = source["type"] as? String else { return nil }

        switch type {
        case "contextdataKey":
            guard let path = source["value"] as? String, !path.isEmpty else { return nil }
            return LookupEngine.resolveValueAtPath(path, in: eventData)

        case "uuid":
            return EventSerializerEngine.generateSerialID()

        case "ecid":
            let identity = getSharedState(
                extensionName: "com.adobe.module.identity",
                event: event
            )?.value
            return identity?["mid"] as? String

        case "literal":
            let v = source["value"] as? String
            return (v?.isEmpty == false) ? v : nil

        default:
            log(.debug, "🚀 Set Serialized Events: unknown source type '\(type)'")
            return nil
        }
    }

    /// Resets named accumulators and re-publishes shared state.
    /// Must only be called from within `queue`.
    private func handleResetAccumulators(detail: [String: Any], event: Event) {
        guard let names = detail["accumulatorNames"] as? [String], !names.isEmpty else {
            log(.debug, "🚀 Reset accumulators: no names provided")
            return
        }

        log(.debug, "🚀 Resetting accumulators: \(names)")

        for name in names {
            accumulatorStates[name] = AccumulatorEngine.AccumulatorState()
            let key = Self.accumulatorPrefix + name
            UserDefaults.standard.removeObject(forKey: key)
        }

        // Re-publish shared state with reset values
        var results = macroResults
        for (name, state) in accumulatorStates {
            let config = getSharedState(
                extensionName: "com.adobe.module.configuration",
                event: event
            )?.value
            // Run the same parser the merge path uses so the reset-time output
            // can't drift from the regular update-time output (e.g. if validation
            // tightens, both paths see the change at once).
            let accDict = (config?["airlock.accumulators"] as? [String: [String: Any]])?[name] ?? [:]
            if let accConfig = AccumulatorEngine.parseConfig(accDict) {
                results[name] = AccumulatorEngine.outputValue(state: state, mode: accConfig.mode, delimiter: accConfig.delimiter)
            } else {
                // Accumulator was reset before its config was ever stored — fall
                // back to count mode with the default delimiter so we still emit
                // a value rather than dropping the key from shared state.
                results[name] = AccumulatorEngine.outputValue(state: state, mode: "count")
            }
        }
        createSharedState(data: results, event: event)
    }

    // MARK: - Product String Builder

    /// Action handler for `build-product-string`. Constructs `&&products` from
    /// a configured product array in the parent track event, merges with any
    /// existing `&&products` if `resetMode == "append"`, builds the trigger
    /// `&&events` (reusing the Set Serialized Events resolution helpers), and
    /// dispatches the enriched event.
    ///
    /// Must only be called from within `queue`.
    private func handleBuildProductString(detail: [String: Any], event: Event) -> Event? {
        guard detail["enabled"] as? Bool != false else {
            log(.debug, "🚀 Product String Builder: consequence disabled — skipping")
            return nil
        }

        guard let productArrayKey = detail["productArrayKey"] as? String, !productArrayKey.isEmpty,
              let idKey = detail["idKey"] as? String, !idKey.isEmpty else {
            log(.debug, "🚀 Product String Builder: missing required productArrayKey or idKey")
            return nil
        }

        guard let parentID = event.parentID?.uuidString,
              let eventData = eventCache.consume(id: parentID) else {
            log(.debug, "🚀 Product String Builder: no cached event data for parent — skipping")
            return nil
        }

        let originalType = eventData.keys.contains("action") ? "trackAction" : "trackState"
        var contextdata = eventData["contextdata"] as? [String: Any] ?? [:]

        // 1. Extract the product array. extractProductArray handles native arrays,
        //    JSON strings, and single-dict auto-wrap.
        let products = ProductStringEngine.extractProductArray(at: productArrayKey, from: eventData)

        // 2. Build the field mapping + merchandising rules from detail.
        let mapping = ProductStringEngine.FieldMapping(
            idSource: .objectKey(idKey),
            category: parseValueSource(detail["categorySource"] as? [String: Any]),
            quantityKey: (detail["quantityKey"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            unitPriceKey: (detail["unitPriceKey"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        )
        let merchEvars = parseMerchandisingRules(detail["merchEvars"] as? [[String: Any]] ?? [], requireValue: true)
        let merchEvents = parseMerchandisingRules(detail["merchEvents"] as? [[String: Any]] ?? [], requireValue: false)

        // 3. Construct the products string.
        let newProducts = ProductStringEngine.format(
            products: products,
            mapping: mapping,
            merchEvars: merchEvars,
            merchEvents: merchEvents
        )

        // 4. Merge with existing &&products per resetMode. Default is "reset",
        //    which matches the web-extension's behaviour: the rule fully owns
        //    the products field. "append" is for chained rules where multiple
        //    actions contribute product entries.
        //
        //    Reset must be authoritative — when the action's product array is
        //    empty, the user's "reset" choice means "wipe", not "leave alone".
        //    Otherwise an upstream value would silently survive a reset and
        //    debugging "why is there stale &&products on this hit" becomes very
        //    hard.
        let resetMode = (detail["resetMode"] as? String) ?? "reset"
        let existingProducts = (contextdata["&&products"] as? String) ?? ""
        if resetMode == "append" {
            if !existingProducts.isEmpty, !newProducts.isEmpty {
                contextdata["&&products"] = "\(existingProducts),\(newProducts)"
            } else if !newProducts.isEmpty {
                contextdata["&&products"] = newProducts
            }
            // Append + no new + existing existed: leave the existing value alone.
        } else { // "reset"
            if newProducts.isEmpty {
                contextdata.removeValue(forKey: "&&products")
            } else {
                contextdata["&&products"] = newProducts
            }
        }

        // 5. Build trigger events using the same resolution machinery as
        //    set-serialized-events. Then auto-add the product-scoped custom
        //    event names so analysts don't have to declare them twice.
        var triggerEntries: [EventSerializerEngine.EventEntry] = []
        if let configs = detail["triggerEvents"] as? [[String: Any]] {
            for config in configs {
                if let entry = resolveSerializedEventConfig(config, eventData: eventData, event: event) {
                    triggerEntries.append(entry)
                }
            }
        }
        // Auto-add product-scoped custom event names — but skip any name the
        // analyst already configured as a trigger event, since EventSerializerEngine.merge
        // is new-wins by name. Appending a plain counter would override the
        // analyst's deliberate serial ID / value, silently losing dedup config.
        let configuredNames = Set(triggerEntries.map(\.name))
        for eventName in ProductStringEngine.customEventNames(merchEvents: merchEvents)
            where !configuredNames.contains(eventName) {
            triggerEntries.append(EventSerializerEngine.EventEntry(name: eventName, serialID: nil, value: nil))
        }

        let existingEvents = (contextdata["&&events"] as? String) ?? ""
        let mergedEvents = EventSerializerEngine.mergeIntoString(existing: existingEvents, newEntries: triggerEntries)
        if !mergedEvents.isEmpty {
            contextdata["&&events"] = mergedEvents
        }

        contextdata["airlock"] = Self.extensionVersion
        contextdata["airlock_type"] = originalType

        var resultData = eventData
        resultData["contextdata"] = contextdata

        let finalProducts = (contextdata["&&products"] as? String) ?? ""
        log(.debug, "🚀 Product String Builder: dispatching with &&products='\(finalProducts)' &&events='\(mergedEvents)'")
        return Event(
            name: Self.processedEventName,
            type: EventType.genericTrack,
            source: EventSource.requestContent,
            data: resultData
        )
    }

    /// Parses one `{ type, value }` source descriptor from the consequence detail
    /// into the engine's `ValueSource`. Used for category and merchandising values.
    private func parseValueSource(_ source: [String: Any]?) -> ProductStringEngine.ValueSource {
        guard let source, let type = source["type"] as? String else { return .none }
        switch type {
        case "literal":
            let v = (source["value"] as? String) ?? ""
            return v.isEmpty ? .none : .literal(v)
        case "objectKey":
            let v = (source["value"] as? String) ?? ""
            return v.isEmpty ? .none : .objectKey(v)
        default:
            return .none
        }
    }

    /// Parses the merchandising rows from the consequence detail. `requireValue`
    /// differentiates eVar rows (must have a value source) from event rows
    /// (may be plain counter events with no value).
    private func parseMerchandisingRules(_ raw: [[String: Any]], requireValue: Bool) -> [ProductStringEngine.MerchandisingRule] {
        raw.compactMap { row in
            guard let target = row["target"] as? String, !target.isEmpty else { return nil }
            let valueSource = parseValueSource(row["valueSource"] as? [String: Any])
            if requireValue, case .none = valueSource { return nil }

            // Both path AND value must be non-empty to count as a real condition.
            // A path with empty value would otherwise be interpreted as "match
            // only when the field is empty" — almost certainly not the analyst's
            // intent for a half-filled row. Treat it as unconditional.
            var condition: ProductStringEngine.MatchFilter? = nil
            if let c = row["condition"] as? [String: Any],
               let path = c["path"] as? String, !path.isEmpty,
               let value = c["value"] as? String, !value.isEmpty {
                condition = ProductStringEngine.MatchFilter(path: path, value: value)
            }

            let isBoolean = (row["isBoolean"] as? Bool) ?? false
            return ProductStringEngine.MerchandisingRule(
                condition: condition,
                target: target,
                valueSource: valueSource,
                isBooleanEvent: isBoolean
            )
        }
    }
}
