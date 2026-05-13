import AEPCore
import AEPServices
import JavaScriptCore

public class Airlock: NSObject, Extension {
    public let runtime: ExtensionRuntime
    public let name = "com.maxisdigital.airlock"
    public let friendlyName = "Airlock"
    public static let extensionVersion = "0.1.0"
    public let metadata: [String: String]? = nil

    private lazy var jsContext: JSContext = {
        let ctx = JSContext()!
        // Sandbox: remove access to timers and global state
        ctx.evaluateScript("var setTimeout = undefined; var setInterval = undefined;")
        return ctx
    }()

    /// Cache of recent track event data, keyed by event UUID string.
    /// Used to look up the original payload when a rules consequence fires.
    private var recentTrackEvents: [String: [String: Any]] = [:]
    private let maxCachedEvents = 50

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
            Log.debug(label: friendlyName, "Airlock-enriched event dispatched")
            return
        }

        // Cache the original event data so we can pass it to JS later
        recentTrackEvents[event.id.uuidString] = event.data

        // Evict oldest entries if cache grows too large
        if recentTrackEvents.count > maxCachedEvents {
            let overflow = recentTrackEvents.count - maxCachedEvents
            for key in recentTrackEvents.keys.prefix(overflow) {
                recentTrackEvents.removeValue(forKey: key)
            }
        }
    }

    // MARK: - Rules Engine Response Handling

    private func handleRulesEngineResponse(_ event: Event) {
        guard let consequence = event.data?["triggeredconsequence"] as? [String: Any] else {
            return
        }

        guard let type = consequence["type"] as? String, type == "evaluate-rules",
              let detail = consequence["detail"] as? [String: Any],
              let script = detail["script"] as? String,
              detail["enabled"] as? Bool != false else {
            return
        }

        // Look up the original track event data using the parent event ID
        var eventData: [String: Any] = [:]
        if let parentID = event.parentID?.uuidString,
           let cached = recentTrackEvents[parentID] {
            eventData = cached
            recentTrackEvents.removeValue(forKey: parentID)
        }

        Log.debug(label: friendlyName, "Processing Airlock consequence (eventData keys: \(Array(eventData.keys)))")
        processAirlockAction(script: script, eventData: eventData)
    }

    private func processAirlockAction(script: String, eventData: [String: Any]) {
        guard let result = evaluate(script: script, eventData: eventData) else {
            Log.debug(label: friendlyName, "JavaScript returned null/undefined — event suppressed")
            return
        }

        Log.debug(label: friendlyName, "JavaScript evaluation succeeded — dispatching enriched event")

        let enrichedEvent = Event(
            name: "Airlock Processed Track",
            type: EventType.genericTrack,
            source: EventSource.requestContent,
            data: result
        )

        dispatch(event: enrichedEvent)
    }

    // MARK: - JavaScript Evaluation

    private func evaluate(script: String, eventData: [String: Any]) -> [String: Any]? {
        jsContext.setObject(eventData, forKeyedSubscript: "event" as NSString)

        let wrappedScript = "(function(event) { \(script) })(event);"
        let result = jsContext.evaluateScript(wrappedScript)

        if let exception = jsContext.exception {
            Log.warning(label: friendlyName, "JS evaluation error: \(exception)")
            jsContext.exception = nil
            return nil
        }

        return result?.toDictionary() as? [String: Any]
    }
}
