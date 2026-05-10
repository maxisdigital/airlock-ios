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

        for consequence in consequences {
            guard let type = consequence["type"] as? String, type == "airlock",
                  let detail = consequence["detail"] as? [String: Any],
                  let script = detail["script"] as? String,
                  detail["enabled"] as? Bool != false else {
                continue
            }

            let eventData = detail["eventData"] as? [String: Any] ?? event.data ?? [:]
            processAirlockAction(script: script, eventData: eventData)
        }
    }

    private func processAirlockAction(script: String, eventData: [String: Any]) {
        guard let result = evaluate(script: script, eventData: eventData) else {
            // Script returned null/undefined — suppress the event
            return
        }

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
