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
        """)

        ctx.exception = nil

        // No exceptionHandler — JSC stores exceptions on ctx.exception by default,
        // which is what evaluateRule/evaluateMacro check after each evaluation.

        return ctx
    }
}
