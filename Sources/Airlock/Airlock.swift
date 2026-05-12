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
        
        // Listen to all genericTrack request events to log pre/post Airlock processing
        registerListener(
            type: EventType.genericTrack,
            source: EventSource.requestContent,
            listener: handleGenericTrackRequest
        )
        
        // Listen to ALL events to debug rules engine behavior
        registerListener(
            type: EventType.wildcard,
            source: EventSource.wildcard,
            listener: handleWildcardEvent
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

    // MARK: - Rules Engine Response Handling

    private func handleRulesEngineResponse(_ event: Event) {
        guard let consequences = event.data?["triggeredconsequences"] as? [[String: Any]] else {
            return
        }

        Log.debug(label: friendlyName, "🚀 RULES ENGINE RESPONSE received with \(consequences.count) consequences")

        for consequence in consequences {
            guard let type = consequence["type"] as? String, type == "airlock",
                  let detail = consequence["detail"] as? [String: Any],
                  let script = detail["script"] as? String,
                  detail["enabled"] as? Bool != false else {
                continue
            }

            Log.debug(label: friendlyName, "🚀 Processing Airlock consequence")
            let eventData = detail["eventData"] as? [String: Any] ?? event.data ?? [:]
            processAirlockAction(script: script, eventData: eventData)
        }
    }
    
    private func handleGenericTrackRequest(_ event: Event) {
        // Log all genericTrack.requestContent events to show the flow
        if event.name == "Airlock Processed Track" {
            // This is an Airlock-enriched event
            Log.debug(label: friendlyName, "🚀 AIRLOCK-ENRICHED EVENT DISPATCHED:")
            if let contextdata = event.data?["contextdata"] as? [String: Any] {
                Log.debug(label: friendlyName, "   Context Data: \(contextdata)")
                
                // Highlight enriched fields
                if let notes = contextdata["notes"] {
                    Log.debug(label: friendlyName, "   ✓ notes: \(notes)")
                }
                if let aepTimestamp = contextdata["aep_timestamp"] {
                    Log.debug(label: friendlyName, "   ✓ aep_timestamp: \(aepTimestamp)")
                }
                if let isoTimestamp = contextdata["iso_timestamp"] {
                    Log.debug(label: friendlyName, "   ✓ iso_timestamp: \(isoTimestamp)")
                }
            }
        } else {
            let eventData = event.data ?? [:]
            let contextData = eventData["contextdata"] as? [String: Any] ?? [:]
            let pretty = (
                try? JSONSerialization
                    .data(
                        withJSONObject: contextData,
                        options: [.prettyPrinted, .sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes],
                    )
            )
                .flatMap { String(data: $0, encoding: .utf8) } ?? "\(contextData)"
            if let state = eventData["state"] as? String {
                Log.debug(label: friendlyName, "🚀 trackState(\(state)) with processed contextData")
            } else if let action = eventData["action"] as? String {
                Log.debug(label: friendlyName, "🚀 trackAction(\(action)) with processed contextData")
            } else {
                Log.debug(label: friendlyName, "🚀 trackEvent with processed contextData")
            }
            Log.debug(label: friendlyName, "🚀 \(pretty)")
        }
    }
    
    private func handleWildcardEvent(_ event: Event) {
        // Only log rules engine and configuration events for debugging
        let type = event.type
        let source = event.source
        
        if type.contains("rulesEngine") || type.contains("rules") {
            Log.debug(label: friendlyName, "🚀 RULES EVENT: \(event.name)")
            Log.debug(label: friendlyName, "🚀   Type: \(type)")
            Log.debug(label: friendlyName, "🚀   Source: \(source)")
            if let data = event.data {
                Log.debug(label: friendlyName, "   Data keys: \(Array(data.keys))")
            }
        }
        
        if type.contains("configuration") && source.contains("response") {
            Log.debug(label: friendlyName, "🚀 CONFIG RESPONSE: \(event.name)")
            if let data = event.data {
                Log.debug(label: friendlyName, "   Has rules.url: \(data["rules.url"] != nil)")
            }
        }
    }

    private func processAirlockAction(script: String, eventData: [String: Any]) {
        guard let result = evaluate(script: script, eventData: eventData) else {
            // Script returned null/undefined — suppress the event
            Log.debug(label: friendlyName, "🚀 JavaScript returned null/undefined - event suppressed")
            return
        }

        Log.debug(label: friendlyName, "🚀 JavaScript evaluation succeeded - dispatching enriched event")
        
        let enrichedEvent = Event(
            name: "Airlock Processed Track",
            type: EventType.genericTrack,
            source: EventSource.requestContent,
            data: result
        )
        
        // Log the enriched data before dispatching
        if let contextData = result["contextdata"] as? [String: Any] {
            var highlights: [String] = []
            if let notes = contextData["notes"] { highlights.append("notes=\(notes)") }
            if let timestamp = contextData["aep_timestamp"] { highlights.append("aep_timestamp=\(timestamp)") }
            if highlights.count > 0 {
                Log.debug(label: friendlyName, "   Enriched fields: \(highlights.joined(separator: ", "))")
            }
        }
        
        dispatch(event: enrichedEvent)
    }

    // MARK: - JavaScript Evaluation

    private func evaluate(script: String, eventData: [String: Any]) -> [String: Any]? {
        jsContext.setObject(eventData, forKeyedSubscript: "event" as NSString)

        let wrappedScript = "(function(event) { \(script) })(event);"
        let result = jsContext.evaluateScript(wrappedScript)

        if let exception = jsContext.exception {
            Log.warning(label: friendlyName, "🚀 JS evaluation error: \(exception)")
            jsContext.exception = nil
            return nil
        }

        return result?.toDictionary() as? [String: Any]
    }
}
