import AEPCore
import AEPServices
import Foundation

public class Airlock: NSObject, Extension {
    public let runtime: ExtensionRuntime
    public let name = "com.maxisdigital.airlock"
    public let friendlyName = "Airlock"
    public static let extensionVersion = "0.3.4"
    public let metadata: [String: String]? = nil

    private let scriptEngine = ScriptEngine()
    private var eventCache = EventCache()

    /// Extension-specific log level read from Launch configuration shared state.
    /// Only written inside `queue`; read by `log(_:_:)` which is also called inside `queue`.
    private var configuredLogLevel: LogLevel = .error

    /// Cached macro results — merged with lookup table results at event time.
    /// Only written inside `queue`.
    private var macroResults: [String: Any] = [:]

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
        guard event.name != "Airlock Processed Track" else { return }

        queue.sync {
            self.log(.debug, "🚀 Caching event — name: '\(event.name)', data keys: \(Array(event.data?.keys ?? [:].keys))")

            guard let eventData = event.data else { return }
            self.eventCache.store(id: event.id.uuidString, data: eventData)
            self.resolveLookupTables(eventData: eventData, for: event)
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
            name: "Airlock Processed Track",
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
    private func resolveLookupTables(eventData: [String: Any], for event: Event) {
        let config = getSharedState(
            extensionName: "com.adobe.module.configuration",
            event: event
        )?.value

        guard let tables = config?["airlock.lookupTables"] as? [String: [String: Any]],
              !tables.isEmpty else {
            return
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

        createSharedState(data: results, event: event)
        log(.debug, "🚀 Published shared state with lookup results: \(results)")
    }
}
