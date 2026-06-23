import XCTest
import JavaScriptCore
@testable import Airlock

final class AirlockTests: XCTestCase {
    func testExtensionVersion() {
        XCTAssertEqual(Airlock.extensionVersion, "0.3.17")
    }
}

// MARK: - Data Element Evaluation Tests

/// Tests the JavaScript evaluation patterns used by Airlock's data element resolution.
/// Drives `ScriptEngine.evaluateMacro` directly so the production sandbox setup
/// is the one under test — no parallel copy of the sandbox script to drift.
final class DataElementEvaluationTests: XCTestCase {

    private var engine: ScriptEngine!

    override func setUp() {
        super.setUp()
        engine = ScriptEngine()
    }

    override func tearDown() {
        engine = nil
        super.tearDown()
    }

    // MARK: - Helpers

    /// Assert that the outcome is `.success` and the unwrapped value equals
    /// `expected` (comparing as String). Fails with a descriptive message if
    /// the script suppressed, errored, or timed out.
    private func assertSuccess(
        _ outcome: ScriptEngine.MacroOutcome,
        equals expected: String,
        file: StaticString = #file,
        line: UInt = #line
    ) {
        guard case .success(let value) = outcome else {
            XCTFail("Expected .success but got \(outcome)", file: file, line: line)
            return
        }
        // Numbers come back from JSC as NSNumber; coerce to String for comparison.
        XCTAssertEqual("\(value)", expected, file: file, line: line)
    }

    private func assertEmpty(
        _ outcome: ScriptEngine.MacroOutcome,
        file: StaticString = #file,
        line: UInt = #line
    ) {
        if case .empty = outcome { return }
        XCTFail("Expected .empty but got \(outcome)", file: file, line: line)
    }

    // MARK: - Return Type Tests

    func testReturnsString() {
        assertSuccess(engine.evaluateMacro(script: "return 'hello';", sharedState: [:]), equals: "hello")
    }

    func testReturnsNumber() {
        assertSuccess(engine.evaluateMacro(script: "return 42;", sharedState: [:]), equals: "42")
    }

    func testReturnsBoolean() {
        // coerceJSValue returns Bool for boolean results; "\(true)" → "true".
        assertSuccess(engine.evaluateMacro(script: "return true;", sharedState: [:]), equals: "true")
    }

    func testReturnsComputedString() {
        assertSuccess(engine.evaluateMacro(script: "return 'v' + '1.0';", sharedState: [:]), equals: "v1.0")
    }

    func testReturnsNullWhenNoReturn() {
        assertEmpty(engine.evaluateMacro(script: "var x = 1;", sharedState: [:]))
    }

    func testReturnsExplicitNull() {
        assertEmpty(engine.evaluateMacro(script: "return null;", sharedState: [:]))
    }

    // MARK: - SharedState Access Tests

    func testAccessesSharedStateString() {
        let state: [String: Any] = ["identity": ["mid": "ECID-123"]]
        assertSuccess(
            engine.evaluateMacro(
                script: "return sharedState.identity && sharedState.identity.mid;",
                sharedState: state
            ),
            equals: "ECID-123"
        )
    }

    func testAccessesSharedStateNumber() {
        let state: [String: Any] = ["lifecycle": ["lifecyclecontextdata": ["launches": 5]]]
        assertSuccess(
            engine.evaluateMacro(
                script: "var l = sharedState.lifecycle && sharedState.lifecycle.lifecyclecontextdata; return l && l.launches;",
                sharedState: state
            ),
            equals: "5"
        )
    }

    func testComputesValueFromSharedState() {
        let state: [String: Any] = ["lifecycle": ["lifecyclecontextdata": ["launches": 5]]]
        assertSuccess(
            engine.evaluateMacro(
                script: """
                var launches = sharedState.lifecycle
                  && sharedState.lifecycle.lifecyclecontextdata
                  && sharedState.lifecycle.lifecyclecontextdata.launches;
                return launches > 3 ? "returning" : "new";
                """,
                sharedState: state
            ),
            equals: "returning"
        )
    }

    func testNewUserSegment() {
        let state: [String: Any] = ["lifecycle": ["lifecyclecontextdata": ["launches": 1]]]
        assertSuccess(
            engine.evaluateMacro(
                script: """
                var launches = sharedState.lifecycle
                  && sharedState.lifecycle.lifecyclecontextdata
                  && sharedState.lifecycle.lifecyclecontextdata.launches;
                return launches > 3 ? "returning" : "new";
                """,
                sharedState: state
            ),
            equals: "new"
        )
    }

    func testEmptySharedStateDoesNotCrash() {
        assertSuccess(
            engine.evaluateMacro(
                script: "return sharedState.lifecycle ? 'found' : 'missing';",
                sharedState: [:]
            ),
            equals: "missing"
        )
    }

    // MARK: - No Event Parameter

    func testEventIsNotAvailable() {
        // `event` is bound only for evaluateRule, not evaluateMacro. `typeof event`
        // returns the string "undefined" — the script ran fine, it's just that
        // there's no event symbol in macro scope.
        assertSuccess(
            engine.evaluateMacro(script: "return typeof event;", sharedState: [:]),
            equals: "undefined"
        )
    }

    // MARK: - Error Handling

    func testScriptErrorReturnsEmpty() {
        // evaluateMacro folds exceptions into .empty rather than exposing the
        // JSContext.exception. The contract is: errors don't crash, they just
        // produce no value.
        assertEmpty(engine.evaluateMacro(script: "throw new Error('test error');", sharedState: [:]))
    }

    func testUndefinedPropertyAccessReturnsEmpty() {
        // Accessing .deep on undefined throws → .empty.
        assertEmpty(engine.evaluateMacro(script: "return sharedState.nonexistent.deep.path;", sharedState: [:]))
    }

    func testSafePropertyAccessReturnsEmpty() {
        // The script returns undefined safely (no exception). coerceJSValue
        // collapses undefined → nil, evaluateMacro returns .empty.
        assertEmpty(
            engine.evaluateMacro(
                script: "return sharedState.nonexistent && sharedState.nonexistent.deep;",
                sharedState: [:]
            )
        )
    }

    // MARK: - Sandbox Enforcement

    func testEvalIsBlocked() {
        assertSuccess(engine.evaluateMacro(script: "return typeof eval;", sharedState: [:]), equals: "undefined")
    }

    func testFunctionConstructorIsBlocked() {
        assertSuccess(engine.evaluateMacro(script: "return typeof Function;", sharedState: [:]), equals: "undefined")
    }

    func testPrototypePollutionFails() {
        // Both calls hit the same engine instance (and therefore the same JSContext),
        // so the second script can observe whether the first one polluted the prototype.
        _ = engine.evaluateMacro(script: "({}).__proto__.polluted = true;", sharedState: [:])
        assertEmpty(engine.evaluateMacro(script: "return ({}).polluted;", sharedState: [:]))
    }

    func testThrownExceptionDoesNotLeakIntoNextMacro() {
        // Regression guard: ScriptEngine.evaluateMacro clears ctx.exception before
        // each call. If that ever stops happening, a thrown error from a previous
        // evaluation would be observed by the next macro's exception check and
        // collapse a perfectly good return value to .empty. assertSuccess proves
        // the second macro ran cleanly and produced its value.
        _ = engine.evaluateMacro(script: "throw new Error('boom');", sharedState: [:])
        assertSuccess(engine.evaluateMacro(script: "return 'ok';", sharedState: [:]), equals: "ok")
    }

    func testConstructorChainIsBlocked() {
        // `({}).constructor` returns undefined inside the sandbox, which evaluateMacro
        // surfaces as .empty.
        assertEmpty(engine.evaluateMacro(script: "return ({}).constructor;", sharedState: [:]))
    }

    func testSetTimeoutIsBlocked() {
        assertSuccess(engine.evaluateMacro(script: "return typeof setTimeout;", sharedState: [:]), equals: "undefined")
    }
}

// MARK: - LookupEngine Tests

final class LookupEngineGlobMatchTests: XCTestCase {

    func testExactMatch() {
        XCTAssertTrue(LookupEngine.globMatch(pattern: "home", string: "home"))
    }

    func testNoMatch() {
        XCTAssertFalse(LookupEngine.globMatch(pattern: "home", string: "away"))
    }

    func testStarMatchesEverything() {
        XCTAssertTrue(LookupEngine.globMatch(pattern: "*", string: "anything"))
    }

    func testStarMatchesEmpty() {
        XCTAssertTrue(LookupEngine.globMatch(pattern: "*", string: ""))
    }

    func testStarSuffix() {
        XCTAssertTrue(LookupEngine.globMatch(pattern: "checkout_*", string: "checkout_step1"))
        XCTAssertTrue(LookupEngine.globMatch(pattern: "checkout_*", string: "checkout_"))
        XCTAssertFalse(LookupEngine.globMatch(pattern: "checkout_*", string: "home"))
    }

    func testStarPrefix() {
        XCTAssertTrue(LookupEngine.globMatch(pattern: "*_screen", string: "home_screen"))
        XCTAssertFalse(LookupEngine.globMatch(pattern: "*_screen", string: "home_page"))
    }

    func testStarMiddle() {
        XCTAssertTrue(LookupEngine.globMatch(pattern: "a*b", string: "axyzb"))
        XCTAssertTrue(LookupEngine.globMatch(pattern: "a*b", string: "ab"))
        XCTAssertFalse(LookupEngine.globMatch(pattern: "a*b", string: "axyzc"))
    }

    func testConsecutiveStars() {
        XCTAssertTrue(LookupEngine.globMatch(pattern: "a**b", string: "axyzb"))
        XCTAssertTrue(LookupEngine.globMatch(pattern: "**", string: "anything"))
    }

    func testTrailingStarOnlyPattern() {
        XCTAssertTrue(LookupEngine.globMatch(pattern: "*", string: ""))
        XCTAssertTrue(LookupEngine.globMatch(pattern: "***", string: ""))
    }

    func testQuestionMarkMatchesSingleChar() {
        XCTAssertTrue(LookupEngine.globMatch(pattern: "h?me", string: "home"))
        XCTAssertTrue(LookupEngine.globMatch(pattern: "h?me", string: "hame"))
        XCTAssertFalse(LookupEngine.globMatch(pattern: "h?me", string: "hme"))
        XCTAssertFalse(LookupEngine.globMatch(pattern: "h?me", string: "hoome"))
    }

    func testQuestionMarkAndStar() {
        XCTAssertTrue(LookupEngine.globMatch(pattern: "?*", string: "a"))
        XCTAssertTrue(LookupEngine.globMatch(pattern: "?*", string: "abc"))
        XCTAssertFalse(LookupEngine.globMatch(pattern: "?*", string: ""))
    }

    func testEmptyPatternEmptyString() {
        XCTAssertTrue(LookupEngine.globMatch(pattern: "", string: ""))
    }

    func testEmptyPatternNonEmptyString() {
        XCTAssertFalse(LookupEngine.globMatch(pattern: "", string: "a"))
    }

    func testPatternLongerThanString() {
        XCTAssertFalse(LookupEngine.globMatch(pattern: "abcde", string: "abc"))
    }
}

final class LookupEngineMatchRowsTests: XCTestCase {

    func testExactMatch() {
        let rows: [[String: String]] = [["key": "home", "value": "Home Page"]]
        XCTAssertEqual(LookupEngine.matchLookupRows(sourceValue: "home", rows: rows), "Home Page")
    }

    func testNoMatchReturnsEmptyString() {
        let rows: [[String: String]] = [["key": "home", "value": "Home Page"]]
        XCTAssertEqual(LookupEngine.matchLookupRows(sourceValue: "other", rows: rows), "")
    }

    func testEmptyRowsReturnsEmptyString() {
        XCTAssertEqual(LookupEngine.matchLookupRows(sourceValue: "home", rows: []), "")
    }

    func testWildcardFallback() {
        let rows: [[String: String]] = [
            ["key": "home", "value": "Home Page"],
            ["key": "*", "value": "Other"]
        ]
        XCTAssertEqual(LookupEngine.matchLookupRows(sourceValue: "unknown", rows: rows), "Other")
    }

    func testExactTakesPriorityOverWildcard() {
        let rows: [[String: String]] = [
            ["key": "*", "value": "Catch-all"],
            ["key": "home", "value": "Home Page"]
        ]
        XCTAssertEqual(LookupEngine.matchLookupRows(sourceValue: "home", rows: rows), "Home Page")
    }

    func testGlobMatch() {
        let rows: [[String: String]] = [["key": "checkout_*", "value": "Checkout"]]
        XCTAssertEqual(LookupEngine.matchLookupRows(sourceValue: "checkout_step1", rows: rows), "Checkout")
    }

    func testExactTakesPriorityOverGlob() {
        let rows: [[String: String]] = [
            ["key": "checkout_*", "value": "Checkout (glob)"],
            ["key": "checkout_step1", "value": "Checkout Step 1 (exact)"]
        ]
        XCTAssertEqual(LookupEngine.matchLookupRows(sourceValue: "checkout_step1", rows: rows), "Checkout Step 1 (exact)")
    }

    func testGlobDefinitionOrderMatters() {
        let rows: [[String: String]] = [
            ["key": "a*", "value": "first"],
            ["key": "ab*", "value": "second"]
        ]
        // "a*" matches first so "second" is never reached
        XCTAssertEqual(LookupEngine.matchLookupRows(sourceValue: "abc", rows: rows), "first")
    }

    func testGlobTakesPriorityOverWildcard() {
        let rows: [[String: String]] = [
            ["key": "*", "value": "wildcard"],
            ["key": "checkout_*", "value": "checkout glob"]
        ]
        XCTAssertEqual(LookupEngine.matchLookupRows(sourceValue: "checkout_done", rows: rows), "checkout glob")
    }

    func testMissingKeyOrValueSkipped() {
        let rows: [[String: String]] = [
            ["key": "home"],         // missing value
            ["value": "Orphan"],     // missing key
            ["key": "home", "value": "Home Page"]
        ]
        XCTAssertEqual(LookupEngine.matchLookupRows(sourceValue: "home", rows: rows), "Home Page")
    }
}

final class LookupEngineResolvePathTests: XCTestCase {

    func testSimpleKey() {
        let data: [String: Any] = ["state": "home_screen"]
        XCTAssertEqual(LookupEngine.resolveValueAtPath("state", in: data), "home_screen")
    }

    func testNestedPath() {
        let data: [String: Any] = ["contextdata": ["screen_name": "Home"]]
        XCTAssertEqual(LookupEngine.resolveValueAtPath("contextdata.screen_name", in: data), "Home")
    }

    func testMissingTopLevelKeyReturnsNil() {
        XCTAssertNil(LookupEngine.resolveValueAtPath("missing", in: [:]))
    }

    func testMissingNestedKeyReturnsNil() {
        let data: [String: Any] = ["contextdata": ["other": "value"]]
        XCTAssertNil(LookupEngine.resolveValueAtPath("contextdata.screen_name", in: data))
    }

    func testIntermediateNotDictReturnsNil() {
        let data: [String: Any] = ["contextdata": "not a dict"]
        XCTAssertNil(LookupEngine.resolveValueAtPath("contextdata.screen_name", in: data))
    }

    func testNumberValueConvertsToString() {
        let data: [String: Any] = ["launches": 5 as NSNumber]
        XCTAssertEqual(LookupEngine.resolveValueAtPath("launches", in: data), "5")
    }

    func testDeepNestedPath() {
        let data: [String: Any] = ["a": ["b": ["c": "deep"]]]
        XCTAssertEqual(LookupEngine.resolveValueAtPath("a.b.c", in: data), "deep")
    }
}

// MARK: - EventCache Tests

final class EventCacheTests: XCTestCase {

    func testStoreAndConsume() {
        var cache = EventCache()
        cache.store(id: "a", data: ["action": "tap"])
        let result = cache.consume(id: "a")
        XCTAssertEqual(result?["action"] as? String, "tap")
    }

    func testConsumeRemovesEntry() {
        var cache = EventCache()
        cache.store(id: "a", data: ["action": "tap"])
        _ = cache.consume(id: "a")
        XCTAssertNil(cache.consume(id: "a"))
    }

    func testConsumeReturnsNilForUnknownID() {
        var cache = EventCache()
        XCTAssertNil(cache.consume(id: "unknown"))
    }

    func testEvictionAtCapacity() {
        var cache = EventCache(capacity: 3)
        cache.store(id: "a", data: ["v": "1"])
        cache.store(id: "b", data: ["v": "2"])
        cache.store(id: "c", data: ["v": "3"])
        cache.store(id: "d", data: ["v": "4"])

        // "a" should have been evicted
        XCTAssertNil(cache.consume(id: "a"))
        // "b", "c", "d" should still be present
        XCTAssertNotNil(cache.consume(id: "b"))
        XCTAssertNotNil(cache.consume(id: "c"))
        XCTAssertNotNil(cache.consume(id: "d"))
    }

}

// MARK: - ScriptEngine Tests

final class ScriptEngineTests: XCTestCase {

    private var engine: ScriptEngine!

    override func setUp() {
        super.setUp()
        engine = ScriptEngine()
    }

    override func tearDown() {
        engine = nil
        super.tearDown()
    }

    // MARK: - Rule Evaluation

    func testRuleReturnsSuccess() {
        let outcome = engine.evaluateRule(
            script: "return { action: event.action, enriched: true };",
            eventData: ["action": "tap"],
            sharedState: [:]
        )
        guard case .success(let data) = outcome else {
            return XCTFail("Expected success")
        }
        XCTAssertEqual(data["action"] as? String, "tap")
        XCTAssertEqual(data["enriched"] as? Bool, true)
    }

    func testRuleReturnsNilOnUndefined() {
        let outcome = engine.evaluateRule(
            script: "var x = 1;",
            eventData: ["action": "tap"],
            sharedState: [:]
        )
        XCTAssertNil(outcome)
    }

    func testRuleScriptError() {
        let outcome = engine.evaluateRule(
            script: "throw new Error('boom');",
            eventData: ["action": "tap"],
            sharedState: [:]
        )
        guard case .scriptError(let data, let msg) = outcome else {
            return XCTFail("Expected scriptError")
        }
        XCTAssertEqual(data["action"] as? String, "tap")
        XCTAssertTrue(msg.contains("boom"))
    }

    func testRuleAccessesSharedState() {
        let outcome = engine.evaluateRule(
            script: "return { segment: sharedState.lifecycle.launches > 3 ? 'returning' : 'new' };",
            eventData: [:],
            sharedState: ["lifecycle": ["launches": 5]]
        )
        guard case .success(let data) = outcome else {
            return XCTFail("Expected success")
        }
        XCTAssertEqual(data["segment"] as? String, "returning")
    }

    // MARK: - Macro Evaluation

    func testMacroReturnsString() {
        let outcome = engine.evaluateMacro(script: "return 'hello';", sharedState: [:])
        guard case .success(let value) = outcome else {
            return XCTFail("Expected success")
        }
        XCTAssertEqual(value as? String, "hello")
    }

    func testMacroReturnsNumber() {
        let outcome = engine.evaluateMacro(script: "return 42;", sharedState: [:])
        guard case .success(let value) = outcome else {
            return XCTFail("Expected success")
        }
        XCTAssertEqual(value as? NSNumber, 42)
    }

    func testMacroReturnsBool() {
        let outcome = engine.evaluateMacro(script: "return true;", sharedState: [:])
        guard case .success(let value) = outcome else {
            return XCTFail("Expected success")
        }
        XCTAssertEqual(value as? Bool, true)
    }

    func testMacroReturnsEmptyOnError() {
        let outcome = engine.evaluateMacro(script: "throw new Error('fail');", sharedState: [:])
        guard case .empty = outcome else {
            return XCTFail("Expected empty")
        }
    }

    func testMacroReturnsEmptyOnUndefined() {
        let outcome = engine.evaluateMacro(script: "var x = 1;", sharedState: [:])
        guard case .empty = outcome else {
            return XCTFail("Expected empty")
        }
    }

    func testMacroAccessesSharedState() {
        let outcome = engine.evaluateMacro(
            script: "return sharedState.identity && sharedState.identity.mid;",
            sharedState: ["identity": ["mid": "ECID-123"]]
        )
        guard case .success(let value) = outcome else {
            return XCTFail("Expected success")
        }
        XCTAssertEqual(value as? String, "ECID-123")
    }

    // MARK: - Sandbox Enforcement

    func testSandboxBlocksEval() {
        let outcome = engine.evaluateMacro(script: "return typeof eval;", sharedState: [:])
        guard case .success(let value) = outcome else {
            return XCTFail("Expected success")
        }
        XCTAssertEqual(value as? String, "undefined")
    }

    func testSandboxBlocksFunction() {
        let outcome = engine.evaluateMacro(script: "return typeof Function;", sharedState: [:])
        guard case .success(let value) = outcome else {
            return XCTFail("Expected success")
        }
        XCTAssertEqual(value as? String, "undefined")
    }

    func testSandboxBlocksSetTimeout() {
        let outcome = engine.evaluateMacro(script: "return typeof setTimeout;", sharedState: [:])
        guard case .success(let value) = outcome else {
            return XCTFail("Expected success")
        }
        XCTAssertEqual(value as? String, "undefined")
    }

    func testSandboxPreventsPrototypePollution() {
        _ = engine.evaluateMacro(script: "({}).__proto__.polluted = true;", sharedState: [:])
        let outcome = engine.evaluateMacro(script: "return ({}).polluted;", sharedState: [:])
        guard case .empty = outcome else {
            return XCTFail("Expected empty (undefined)")
        }
    }

    // Note: Timeout tests with infinite loops (while(true)) are not feasible here
    // because JavaScriptCore has no cancellation mechanism — the JSC thread stays
    // blocked even after the DispatchGroup timeout fires. The timeout protection
    // works in production (returns nil to the caller, resets the context) but would
    // hang the test runner.

    // MARK: - serializeEvent helper

    func testSerializeEventInjectsIntoEmptyEvents() {
        let outcome = engine.evaluateRule(
            script: "serializeEvent('event1', 'ORD-99'); return event;",
            eventData: ["action": "tap", "contextdata": ["foo": "bar"]],
            sharedState: [:]
        )
        guard case .success(let data) = outcome,
              let cd = data["contextdata"] as? [String: Any] else {
            return XCTFail("Expected success with contextdata")
        }
        XCTAssertEqual(cd["&&events"] as? String, "event1:ORD-99")
    }

    func testSerializeEventMergesAndOverridesByName() {
        // Mirrors EventSerializerEngineMergeTests.testMergeNewWinsOnConflict —
        // confirms the JS helper has the same semantics as the Swift engine.
        let outcome = engine.evaluateRule(
            script: """
                serializeEvent('event1', 'NEW-ID');
                return event;
            """,
            eventData: ["contextdata": ["&&events": "event1,event2=5"]],
            sharedState: [:]
        )
        guard case .success(let data) = outcome,
              let cd = data["contextdata"] as? [String: Any] else {
            return XCTFail("Expected success with contextdata")
        }
        XCTAssertEqual(cd["&&events"] as? String, "event1:NEW-ID,event2=5")
    }

    func testSerializeEventStripsReservedCharsInArguments() {
        // JS-side regression: arguments containing reserved chars must not
        // forge new events in the wire format.
        let outcome = engine.evaluateRule(
            script: "serializeEvent('event1', 'ORD,99', '5:bad'); return event;",
            eventData: ["contextdata": [:]],
            sharedState: [:]
        )
        guard case .success(let data) = outcome,
              let cd = data["contextdata"] as? [String: Any] else {
            return XCTFail("Expected success")
        }
        XCTAssertEqual(cd["&&events"] as? String, "event1:ORD99=5bad")
    }

    func testBuildProductStringHelperWritesContextdata() {
        // Smoke test that the JS-side helper produces a Swift-engine-equivalent
        // result for a simple two-product case. Full coverage of merch/event
        // combinations lives in the Swift ProductStringEngine tests; this
        // confirms only that the helper is wired and writes back to `event`.
        let outcome = engine.evaluateRule(
            script: """
                buildProductString({
                    products: [
                        { name: 'T-Shirt', cat: 'Apparel', qty: '2', price: '29.99' },
                        { name: 'Mug',     cat: 'Accessories', qty: '1', price: '12.50' }
                    ],
                    idKey: 'name',
                    categoryKey: 'cat',
                    quantityKey: 'qty',
                    unitPriceKey: 'price'
                });
                return event;
            """,
            eventData: ["contextdata": [:]],
            sharedState: [:]
        )
        guard case .success(let data) = outcome,
              let cd = data["contextdata"] as? [String: Any] else {
            return XCTFail("Expected success with contextdata")
        }
        XCTAssertEqual(cd["&&products"] as? String, "Apparel;T-Shirt;2;59.98;;,Accessories;Mug;1;12.5;;")
    }

    func testSerializeEventCounterAndValuedForms() {
        let outcome = engine.evaluateRule(
            script: """
                serializeEvent('event1');
                serializeEvent('event2', null, 49.99);
                serializeEvent('event3', 'ID', 5);
                return event;
            """,
            eventData: ["contextdata": [:]],
            sharedState: [:]
        )
        guard case .success(let data) = outcome,
              let cd = data["contextdata"] as? [String: Any] else {
            return XCTFail("Expected success")
        }
        XCTAssertEqual(cd["&&events"] as? String, "event1,event2=49.99,event3:ID=5")
    }
}

// MARK: - AccumulatorEngine Tests

final class AccumulatorEngineUpdateTests: XCTestCase {

    // MARK: - Count Mode

    func testCountIncrementNoFilter() {
        let config = AccumulatorEngine.AccumulatorConfig(
            mode: "count", persistence: "session",
            incrementFilter: nil, decrementFilter: nil,
            valueKey: nil, itemCap: 0
        )
        var state = AccumulatorEngine.AccumulatorState()
        state = AccumulatorEngine.update(state: state, config: config, eventData: ["action": "anything"])
        XCTAssertEqual(state.count, 1)
        state = AccumulatorEngine.update(state: state, config: config, eventData: ["action": "other"])
        XCTAssertEqual(state.count, 2)
    }

    func testCountIncrementWithFilter() {
        let config = AccumulatorEngine.AccumulatorConfig(
            mode: "count", persistence: "session",
            incrementFilter: AccumulatorEngine.MatchFilter(path: "action", value: "add_to_cart"),
            decrementFilter: nil, valueKey: nil, itemCap: 0
        )
        var state = AccumulatorEngine.AccumulatorState()
        state = AccumulatorEngine.update(state: state, config: config, eventData: ["action": "add_to_cart"])
        XCTAssertEqual(state.count, 1)
        state = AccumulatorEngine.update(state: state, config: config, eventData: ["action": "view_product"])
        XCTAssertEqual(state.count, 1, "Non-matching event should not increment")
    }

    func testCountDecrement() {
        let config = AccumulatorEngine.AccumulatorConfig(
            mode: "count", persistence: "session",
            incrementFilter: AccumulatorEngine.MatchFilter(path: "action", value: "add_to_cart"),
            decrementFilter: AccumulatorEngine.MatchFilter(path: "action", value: "remove_from_cart"),
            valueKey: nil, itemCap: 0
        )
        var state = AccumulatorEngine.AccumulatorState()
        state = AccumulatorEngine.update(state: state, config: config, eventData: ["action": "add_to_cart"])
        state = AccumulatorEngine.update(state: state, config: config, eventData: ["action": "add_to_cart"])
        XCTAssertEqual(state.count, 2)
        state = AccumulatorEngine.update(state: state, config: config, eventData: ["action": "remove_from_cart"])
        XCTAssertEqual(state.count, 1)
    }

    func testCountDecrementFloorsAtZero() {
        let config = AccumulatorEngine.AccumulatorConfig(
            mode: "count", persistence: "session",
            incrementFilter: AccumulatorEngine.MatchFilter(path: "action", value: "add"),
            decrementFilter: AccumulatorEngine.MatchFilter(path: "action", value: "remove"),
            valueKey: nil, itemCap: 0
        )
        var state = AccumulatorEngine.AccumulatorState()
        state = AccumulatorEngine.update(state: state, config: config, eventData: ["action": "remove"])
        XCTAssertEqual(state.count, 0)
    }

    // MARK: - Sum Mode

    func testSumIncrement() {
        let config = AccumulatorEngine.AccumulatorConfig(
            mode: "sum", persistence: "session",
            incrementFilter: nil, decrementFilter: nil,
            valueKey: "contextdata.price", itemCap: 0
        )
        var state = AccumulatorEngine.AccumulatorState()
        state = AccumulatorEngine.update(state: state, config: config, eventData: ["contextdata": ["price": "9.99"]])
        XCTAssertEqual(state.sum, 9.99, accuracy: 0.001)
        state = AccumulatorEngine.update(state: state, config: config, eventData: ["contextdata": ["price": "5.50"]])
        XCTAssertEqual(state.sum, 15.49, accuracy: 0.001)
    }

    func testSumDecrement() {
        let config = AccumulatorEngine.AccumulatorConfig(
            mode: "sum", persistence: "session",
            incrementFilter: AccumulatorEngine.MatchFilter(path: "action", value: "add"),
            decrementFilter: AccumulatorEngine.MatchFilter(path: "action", value: "remove"),
            valueKey: "contextdata.price", itemCap: 0
        )
        var state = AccumulatorEngine.AccumulatorState()
        state = AccumulatorEngine.update(state: state, config: config, eventData: ["action": "add", "contextdata": ["price": "20"]])
        XCTAssertEqual(state.sum, 20.0, accuracy: 0.001)
        state = AccumulatorEngine.update(state: state, config: config, eventData: ["action": "remove", "contextdata": ["price": "8"]])
        XCTAssertEqual(state.sum, 12.0, accuracy: 0.001)
    }

    func testSumDecrementFloorsAtZero() {
        let config = AccumulatorEngine.AccumulatorConfig(
            mode: "sum", persistence: "session",
            incrementFilter: AccumulatorEngine.MatchFilter(path: "action", value: "add"),
            decrementFilter: AccumulatorEngine.MatchFilter(path: "action", value: "remove"),
            valueKey: "contextdata.price", itemCap: 0
        )
        var state = AccumulatorEngine.AccumulatorState()
        // Decrement from zero must not produce a negative sum.
        state = AccumulatorEngine.update(state: state, config: config, eventData: ["action": "remove", "contextdata": ["price": "5"]])
        XCTAssertEqual(state.sum, 0.0, accuracy: 0.001)
        // Decrement larger than current sum also floors to zero, never goes negative.
        state = AccumulatorEngine.update(state: state, config: config, eventData: ["action": "add", "contextdata": ["price": "3"]])
        state = AccumulatorEngine.update(state: state, config: config, eventData: ["action": "remove", "contextdata": ["price": "10"]])
        XCTAssertEqual(state.sum, 0.0, accuracy: 0.001)
    }

    func testSumMissingValueKeyUnchanged() {
        let config = AccumulatorEngine.AccumulatorConfig(
            mode: "sum", persistence: "session",
            incrementFilter: nil, decrementFilter: nil,
            valueKey: "contextdata.price", itemCap: 0
        )
        let state = AccumulatorEngine.AccumulatorState()
        let updated = AccumulatorEngine.update(state: state, config: config, eventData: ["contextdata": ["other": "5"]])
        XCTAssertEqual(updated.sum, 0.0)
    }

    func testSumNonNumericValueIgnored() {
        let config = AccumulatorEngine.AccumulatorConfig(
            mode: "sum", persistence: "session",
            incrementFilter: nil, decrementFilter: nil,
            valueKey: "contextdata.price", itemCap: 0
        )
        let state = AccumulatorEngine.AccumulatorState()
        let updated = AccumulatorEngine.update(state: state, config: config, eventData: ["contextdata": ["price": "abc"]])
        XCTAssertEqual(updated.sum, 0.0)
    }

    // MARK: - Average Mode

    func testAverageMultipleValues() {
        let config = AccumulatorEngine.AccumulatorConfig(
            mode: "average", persistence: "session",
            incrementFilter: nil, decrementFilter: nil,
            valueKey: "contextdata.price", itemCap: 0
        )
        var state = AccumulatorEngine.AccumulatorState()
        state = AccumulatorEngine.update(state: state, config: config, eventData: ["contextdata": ["price": "10"]])
        state = AccumulatorEngine.update(state: state, config: config, eventData: ["contextdata": ["price": "20"]])
        state = AccumulatorEngine.update(state: state, config: config, eventData: ["contextdata": ["price": "30"]])
        XCTAssertEqual(AccumulatorEngine.outputValue(state: state, mode: "average"), "20")
    }

    func testAverageZeroCountReturnsEmpty() {
        let state = AccumulatorEngine.AccumulatorState()
        XCTAssertEqual(AccumulatorEngine.outputValue(state: state, mode: "average"), "")
    }

    // MARK: - Max Mode

    func testMaxFirstValue() {
        let config = AccumulatorEngine.AccumulatorConfig(
            mode: "max", persistence: "session",
            incrementFilter: nil, decrementFilter: nil,
            valueKey: "contextdata.price", itemCap: 0
        )
        var state = AccumulatorEngine.AccumulatorState()
        state = AccumulatorEngine.update(state: state, config: config, eventData: ["contextdata": ["price": "15"]])
        XCTAssertEqual(state.currentMax, 15.0)
    }

    func testMaxHigherValueReplaces() {
        let config = AccumulatorEngine.AccumulatorConfig(
            mode: "max", persistence: "session",
            incrementFilter: nil, decrementFilter: nil,
            valueKey: "contextdata.price", itemCap: 0
        )
        var state = AccumulatorEngine.AccumulatorState()
        state = AccumulatorEngine.update(state: state, config: config, eventData: ["contextdata": ["price": "10"]])
        state = AccumulatorEngine.update(state: state, config: config, eventData: ["contextdata": ["price": "25"]])
        XCTAssertEqual(state.currentMax, 25.0)
    }

    func testMaxLowerValueDoesNotReplace() {
        let config = AccumulatorEngine.AccumulatorConfig(
            mode: "max", persistence: "session",
            incrementFilter: nil, decrementFilter: nil,
            valueKey: "contextdata.price", itemCap: 0
        )
        var state = AccumulatorEngine.AccumulatorState()
        state = AccumulatorEngine.update(state: state, config: config, eventData: ["contextdata": ["price": "25"]])
        state = AccumulatorEngine.update(state: state, config: config, eventData: ["contextdata": ["price": "10"]])
        XCTAssertEqual(state.currentMax, 25.0)
    }

    func testMaxBeforeAnyMatchReturnsEmpty() {
        let state = AccumulatorEngine.AccumulatorState()
        XCTAssertEqual(AccumulatorEngine.outputValue(state: state, mode: "max"), "")
    }

    // MARK: - Min Mode

    func testMinFirstValue() {
        let config = AccumulatorEngine.AccumulatorConfig(
            mode: "min", persistence: "session",
            incrementFilter: nil, decrementFilter: nil,
            valueKey: "contextdata.price", itemCap: 0
        )
        var state = AccumulatorEngine.AccumulatorState()
        state = AccumulatorEngine.update(state: state, config: config, eventData: ["contextdata": ["price": "15"]])
        XCTAssertEqual(state.currentMin, 15.0)
    }

    func testMinLowerValueReplaces() {
        let config = AccumulatorEngine.AccumulatorConfig(
            mode: "min", persistence: "session",
            incrementFilter: nil, decrementFilter: nil,
            valueKey: "contextdata.price", itemCap: 0
        )
        var state = AccumulatorEngine.AccumulatorState()
        state = AccumulatorEngine.update(state: state, config: config, eventData: ["contextdata": ["price": "20"]])
        state = AccumulatorEngine.update(state: state, config: config, eventData: ["contextdata": ["price": "5"]])
        XCTAssertEqual(state.currentMin, 5.0)
    }

    func testMinHigherValueDoesNotReplace() {
        let config = AccumulatorEngine.AccumulatorConfig(
            mode: "min", persistence: "session",
            incrementFilter: nil, decrementFilter: nil,
            valueKey: "contextdata.price", itemCap: 0
        )
        var state = AccumulatorEngine.AccumulatorState()
        state = AccumulatorEngine.update(state: state, config: config, eventData: ["contextdata": ["price": "5"]])
        state = AccumulatorEngine.update(state: state, config: config, eventData: ["contextdata": ["price": "20"]])
        XCTAssertEqual(state.currentMin, 5.0)
    }

    func testMinBeforeAnyMatchReturnsEmpty() {
        let state = AccumulatorEngine.AccumulatorState()
        XCTAssertEqual(AccumulatorEngine.outputValue(state: state, mode: "min"), "")
    }

    // MARK: - Collect Distinct Mode

    func testCollectDistinctAddsUniqueValues() {
        let config = AccumulatorEngine.AccumulatorConfig(
            mode: "collect_distinct", persistence: "session",
            incrementFilter: nil, decrementFilter: nil,
            valueKey: "contextdata.category", itemCap: 0
        )
        var state = AccumulatorEngine.AccumulatorState()
        state = AccumulatorEngine.update(state: state, config: config, eventData: ["contextdata": ["category": "Electronics"]])
        state = AccumulatorEngine.update(state: state, config: config, eventData: ["contextdata": ["category": "Food"]])
        state = AccumulatorEngine.update(state: state, config: config, eventData: ["contextdata": ["category": "Toys"]])
        XCTAssertEqual(AccumulatorEngine.outputValue(state: state, mode: "collect_distinct"), "Electronics,Food,Toys")
    }

    func testCollectDistinctPreservesInsertionOrder() {
        let config = AccumulatorEngine.AccumulatorConfig(
            mode: "collect_distinct", persistence: "session",
            incrementFilter: nil, decrementFilter: nil,
            valueKey: "contextdata.category", itemCap: 0
        )
        var state = AccumulatorEngine.AccumulatorState()
        // Insert in non-alphabetical order; output must preserve insertion order, not sort.
        for category in ["zeta", "alpha", "mu"] {
            state = AccumulatorEngine.update(state: state, config: config, eventData: ["contextdata": ["category": category]])
        }
        XCTAssertEqual(AccumulatorEngine.outputValue(state: state, mode: "collect_distinct"), "zeta,alpha,mu")
    }

    func testCollectDistinctIgnoresDuplicates() {
        let config = AccumulatorEngine.AccumulatorConfig(
            mode: "collect_distinct", persistence: "session",
            incrementFilter: nil, decrementFilter: nil,
            valueKey: "contextdata.category", itemCap: 0
        )
        var state = AccumulatorEngine.AccumulatorState()
        state = AccumulatorEngine.update(state: state, config: config, eventData: ["contextdata": ["category": "Food"]])
        state = AccumulatorEngine.update(state: state, config: config, eventData: ["contextdata": ["category": "Food"]])
        XCTAssertEqual(state.items.count, 1)
    }

    func testCollectDistinctRespectsCap() {
        let config = AccumulatorEngine.AccumulatorConfig(
            mode: "collect_distinct", persistence: "session",
            incrementFilter: nil, decrementFilter: nil,
            valueKey: "contextdata.category", itemCap: 2
        )
        var state = AccumulatorEngine.AccumulatorState()
        state = AccumulatorEngine.update(state: state, config: config, eventData: ["contextdata": ["category": "A"]])
        state = AccumulatorEngine.update(state: state, config: config, eventData: ["contextdata": ["category": "B"]])
        state = AccumulatorEngine.update(state: state, config: config, eventData: ["contextdata": ["category": "C"]])
        XCTAssertEqual(state.items.count, 2, "Third item should be rejected due to cap")
    }

    func testCollectDistinctStripsConfiguredDelimiterFromItems() {
        // An item value containing the configured delimiter would otherwise forge
        // phantom list items on the next downstream parse. Mirrors the sanitisation
        // EventSerializerEngine.format applies to &&events entries.
        let config = AccumulatorEngine.AccumulatorConfig(
            mode: "collect_distinct", persistence: "session",
            incrementFilter: nil, decrementFilter: nil,
            valueKey: "contextdata.category", itemCap: 0,
            delimiter: "|"
        )
        var state = AccumulatorEngine.AccumulatorState()
        state = AccumulatorEngine.update(state: state, config: config,
                                         eventData: ["contextdata": ["category": "outdoor|garden"]])
        state = AccumulatorEngine.update(state: state, config: config,
                                         eventData: ["contextdata": ["category": "sports"]])
        XCTAssertEqual(
            AccumulatorEngine.outputValue(state: state, mode: "collect_distinct", delimiter: "|"),
            "outdoorgarden|sports"
        )
        // Critical: a downstream parser splitting on "|" must see exactly 2 entries.
        XCTAssertEqual(
            AccumulatorEngine.outputValue(state: state, mode: "collect_distinct", delimiter: "|")
                .split(separator: "|").count,
            2
        )
    }

    func testCollectDistinctUsesConfiguredDelimiter() {
        // collect_distinct output joins items with the configured delimiter
        // rather than the default comma. Useful when the consuming Analytics
        // variable already uses comma as a separator (list props/vars).
        var state = AccumulatorEngine.AccumulatorState()
        state.items = ["produce", "bakery", "frozen"]
        XCTAssertEqual(
            AccumulatorEngine.outputValue(state: state, mode: "collect_distinct", delimiter: "|"),
            "produce|bakery|frozen"
        )
    }

    func testCollectDistinctDefaultsToCommaWhenDelimiterOmitted() {
        // The delimiter parameter is optional — back-compat for any caller
        // still using the pre-#50 two-arg form.
        var state = AccumulatorEngine.AccumulatorState()
        state.items = ["a", "b"]
        XCTAssertEqual(
            AccumulatorEngine.outputValue(state: state, mode: "collect_distinct"),
            "a,b"
        )
    }

    func testParseConfigRejectsUnknownDelimiter() {
        // A delimiter not in the allowed set must fall back to "," rather than
        // letting an arbitrary string (or a multi-char value) slip through.
        let cfg = AccumulatorEngine.parseConfig([
            "mode": "collect_distinct",
            "delimiter": "<>"  // not allowed
        ])
        XCTAssertEqual(cfg?.delimiter, ",")
    }

    func testParseConfigAcceptsPipeDelimiter() {
        let cfg = AccumulatorEngine.parseConfig([
            "mode": "collect_distinct",
            "delimiter": "|"
        ])
        XCTAssertEqual(cfg?.delimiter, "|")
    }

    func testCollectDistinctNoCap() {
        let config = AccumulatorEngine.AccumulatorConfig(
            mode: "collect_distinct", persistence: "session",
            incrementFilter: nil, decrementFilter: nil,
            valueKey: "contextdata.category", itemCap: 0
        )
        var state = AccumulatorEngine.AccumulatorState()
        for i in 0..<10 {
            state = AccumulatorEngine.update(state: state, config: config, eventData: ["contextdata": ["category": "item\(i)"]])
        }
        XCTAssertEqual(state.items.count, 10, "All items should be accepted when cap is 0")
    }
}

// MARK: - AccumulatorEngine Output Tests

final class AccumulatorEngineOutputTests: XCTestCase {

    func testCountOutput() {
        var state = AccumulatorEngine.AccumulatorState()
        state.count = 5
        XCTAssertEqual(AccumulatorEngine.outputValue(state: state, mode: "count"), "5")
    }

    func testSumOutputWholeNumber() {
        var state = AccumulatorEngine.AccumulatorState()
        state.sum = 42.0
        XCTAssertEqual(AccumulatorEngine.outputValue(state: state, mode: "sum"), "42")
    }

    func testSumOutputDecimal() {
        var state = AccumulatorEngine.AccumulatorState()
        state.sum = 42.5
        XCTAssertEqual(AccumulatorEngine.outputValue(state: state, mode: "sum"), "42.5")
    }

    func testAverageOutputTruncatesFloatingPointNoise() {
        // 10 / 3 = 3.333... — without precision capping this serialises as
        // "3.3333333333333335" which is hostile in an Analytics report.
        var state = AccumulatorEngine.AccumulatorState()
        state.sum = 10.0
        state.sampleCount = 3
        XCTAssertEqual(AccumulatorEngine.outputValue(state: state, mode: "average"), "3.3333")
    }

    func testSumModeDoesNotAffectAverageDenominator() {
        // Regression guard: state.count must not be reused as the average denominator.
        // If a user ever switches an accumulator from `sum` to `average`, average must
        // start with sampleCount=0 even though count may be non-zero from past use.
        var state = AccumulatorEngine.AccumulatorState()
        state.count = 5      // legacy count from before mode switch
        state.sum = 100.0
        state.sampleCount = 0
        XCTAssertEqual(AccumulatorEngine.outputValue(state: state, mode: "average"), "",
                       "Average with sampleCount=0 must return empty string regardless of state.count")
    }
}

// MARK: - AccumulatorEngine Config Parsing Tests

final class AccumulatorEngineConfigTests: XCTestCase {

    func testParseValidCountConfig() {
        let dict: [String: Any] = [
            "mode": "count",
            "persistence": "user",
            "incrementFilter": ["path": "action", "value": "add_to_cart"]
        ]
        let config = AccumulatorEngine.parseConfig(dict)
        XCTAssertNotNil(config)
        XCTAssertEqual(config?.mode, "count")
        XCTAssertEqual(config?.persistence, "user")
        XCTAssertEqual(config?.incrementFilter?.path, "action")
        XCTAssertEqual(config?.incrementFilter?.value, "add_to_cart")
    }

    func testParseMissingModeReturnsNil() {
        let dict: [String: Any] = ["persistence": "session"]
        XCTAssertNil(AccumulatorEngine.parseConfig(dict))
    }

    func testParseInvalidModeReturnsNil() {
        let dict: [String: Any] = ["mode": "histogram"]
        XCTAssertNil(AccumulatorEngine.parseConfig(dict))
    }

    func testParseDefaultPersistenceIsSession() {
        let dict: [String: Any] = ["mode": "count"]
        let config = AccumulatorEngine.parseConfig(dict)
        XCTAssertEqual(config?.persistence, "session")
    }

    func testParseDecrementFilterIgnoredForMax() {
        let dict: [String: Any] = [
            "mode": "max",
            "decrementFilter": ["path": "action", "value": "remove"]
        ]
        let config = AccumulatorEngine.parseConfig(dict)
        XCTAssertNil(config?.decrementFilter, "decrementFilter should be ignored for non-count/sum modes")
    }
}

// MARK: - AccumulatorEngine Filter Matching Tests

final class AccumulatorEngineFilterTests: XCTestCase {

    func testFilterExactMatch() {
        let filter = AccumulatorEngine.MatchFilter(path: "action", value: "add_to_cart")
        XCTAssertTrue(AccumulatorEngine.matches(filter: filter, eventData: ["action": "add_to_cart"]))
    }

    func testFilterNoMatch() {
        let filter = AccumulatorEngine.MatchFilter(path: "action", value: "add_to_cart")
        XCTAssertFalse(AccumulatorEngine.matches(filter: filter, eventData: ["action": "view_product"]))
    }

    func testFilterNestedPath() {
        let filter = AccumulatorEngine.MatchFilter(path: "contextdata.product_category", value: "Apparel")
        XCTAssertTrue(AccumulatorEngine.matches(filter: filter, eventData: ["contextdata": ["product_category": "Apparel"]]))
    }

    func testFilterMissingPathReturnsFalse() {
        let filter = AccumulatorEngine.MatchFilter(path: "contextdata.missing", value: "x")
        XCTAssertFalse(AccumulatorEngine.matches(filter: filter, eventData: ["contextdata": ["other": "y"]]))
    }
}

// MARK: - AccumulatorEngine Serialization Tests

final class AccumulatorEngineSerializationTests: XCTestCase {

    func testSerializeDeserializeRoundTrip() {
        var state = AccumulatorEngine.AccumulatorState()
        state.count = 3
        state.sum = 42.5
        state.currentMax = 20.0
        state.currentMin = 5.0
        state.sampleCount = 2
        state.items = ["A", "B", "C"]

        let dict = AccumulatorEngine.serialize(state: state)
        let restored = AccumulatorEngine.deserialize(dict)

        XCTAssertEqual(restored.count, 3)
        XCTAssertEqual(restored.sum, 42.5, accuracy: 0.001)
        XCTAssertEqual(restored.sampleCount, 2)
        XCTAssertEqual(restored.currentMax, 20.0)
        XCTAssertEqual(restored.currentMin, 5.0)
        XCTAssertEqual(restored.items, ["A", "B", "C"], "Insertion order must survive a round-trip")
    }

    func testDeserializeEmptyDictReturnsDefaults() {
        let state = AccumulatorEngine.deserialize([:])
        XCTAssertEqual(state.count, 0)
        XCTAssertEqual(state.sum, 0.0)
        XCTAssertNil(state.currentMax)
        XCTAssertNil(state.currentMin)
        XCTAssertTrue(state.items.isEmpty)
    }
}

// MARK: - EventSerializerEngine Parsing Tests

final class EventSerializerEngineParsingTests: XCTestCase {

    func testParseEmptyStringYieldsNoEntries() {
        XCTAssertEqual(EventSerializerEngine.parse(""), [])
    }

    func testParseSingleCounter() {
        let entries = EventSerializerEngine.parse("event1")
        XCTAssertEqual(entries, [EventSerializerEngine.EventEntry(name: "event1", serialID: nil, value: nil)])
    }

    func testParseSingleValued() {
        let entries = EventSerializerEngine.parse("event1=5")
        XCTAssertEqual(entries, [EventSerializerEngine.EventEntry(name: "event1", serialID: nil, value: "5")])
    }

    func testParseSingleSerialised() {
        let entries = EventSerializerEngine.parse("event1:ORD-99")
        XCTAssertEqual(entries, [EventSerializerEngine.EventEntry(name: "event1", serialID: "ORD-99", value: nil)])
    }

    func testParseSerialisedAndValued() {
        let entries = EventSerializerEngine.parse("event1:ORD-99=49.99")
        XCTAssertEqual(entries, [EventSerializerEngine.EventEntry(name: "event1", serialID: "ORD-99", value: "49.99")])
    }

    func testParseMixedList() {
        let entries = EventSerializerEngine.parse("event1,event2=3,event5:ABC,event7:XYZ=10")
        XCTAssertEqual(entries.count, 4)
        XCTAssertEqual(entries[0].name, "event1")
        XCTAssertEqual(entries[1].value, "3")
        XCTAssertEqual(entries[2].serialID, "ABC")
        XCTAssertEqual(entries[3].serialID, "XYZ")
        XCTAssertEqual(entries[3].value, "10")
    }

    func testParseStripsWhitespace() {
        let entries = EventSerializerEngine.parse(" event1 , event2 = 5 ")
        XCTAssertEqual(entries[0].name, "event1")
        XCTAssertEqual(entries[1].name, "event2")
    }

    func testParseSkipsEmptySegments() {
        let entries = EventSerializerEngine.parse("event1,,event2,")
        XCTAssertEqual(entries.count, 2)
    }

    func testParseDropsMalformedNamelessSegment() {
        // ":onlyserial=5" has no name; should be dropped, not crash.
        let entries = EventSerializerEngine.parse("event1,:onlyserial=5,event2")
        XCTAssertEqual(entries.map(\.name), ["event1", "event2"])
    }
}

// MARK: - EventSerializerEngine Formatting Tests

final class EventSerializerEngineFormattingTests: XCTestCase {

    func testFormatRoundTrip() {
        let raw = "event1,event2=3,event5:ABC,event7:XYZ=10"
        let parsed = EventSerializerEngine.parse(raw)
        XCTAssertEqual(EventSerializerEngine.format(parsed), raw)
    }

    func testFormatEmptyEntries() {
        XCTAssertEqual(EventSerializerEngine.format([]), "")
    }

    func testFormatCounter() {
        let entry = EventSerializerEngine.EventEntry(name: "event1", serialID: nil, value: nil)
        XCTAssertEqual(EventSerializerEngine.format([entry]), "event1")
    }

    func testFormatSerialisedAndValued() {
        let entry = EventSerializerEngine.EventEntry(name: "event1", serialID: "ORD-99", value: "49.99")
        XCTAssertEqual(EventSerializerEngine.format([entry]), "event1:ORD-99=49.99")
    }

    func testFormatTreatsEmptyStringsAsAbsent() {
        // A serialID/value of "" should not appear in the output as ":" or "=".
        let entry = EventSerializerEngine.EventEntry(name: "event1", serialID: "", value: "")
        XCTAssertEqual(EventSerializerEngine.format([entry]), "event1")
    }

    func testGeneratedSerialIDFitsAdobeConstraints() {
        // Adobe truncates serialisation IDs to 20 bytes and requires alphanumeric
        // characters only. Our generator must produce IDs that match both constraints
        // without relying on Adobe's truncation, since truncation would silently
        // collapse the random suffix and reintroduce collisions.
        let id = EventSerializerEngine.generateSerialID()
        XCTAssertEqual(id.count, 20, "ID must be exactly 20 chars to use Adobe's full budget")
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789")
        XCTAssertTrue(
            id.unicodeScalars.allSatisfy { allowed.contains($0) },
            "ID must be alphanumeric (lowercase + digits); got '\(id)'"
        )
    }

    func testGeneratedSerialIDsAreUniqueInRapidSuccession() {
        // 100 IDs generated back-to-back in the same millisecond should all differ.
        // The 7-char random suffix gives ~78B possibilities, so a duplicate here
        // would indicate the RNG is broken.
        var seen = Set<String>()
        for _ in 0..<100 {
            seen.insert(EventSerializerEngine.generateSerialID())
        }
        XCTAssertEqual(seen.count, 100)
    }

    func testFormatStripsReservedCharsToBlockInjection() {
        // A serialID containing a comma must not be able to forge a new
        // event entry on the next parse. Reserved chars (, : =) are removed
        // from name, serialID, and value at format time.
        let entry = EventSerializerEngine.EventEntry(
            name: "event1,evil",
            serialID: "ORD,99=bad",
            value: "5:trick"
        )
        let out = EventSerializerEngine.format([entry])
        XCTAssertEqual(out, "event1evil:ORD99bad=5trick")
        // Round-trip: re-parsing the output yields exactly one entry, not two.
        XCTAssertEqual(EventSerializerEngine.parse(out).count, 1)
    }
}

// MARK: - EventSerializerEngine Merge Tests

final class EventSerializerEngineMergeTests: XCTestCase {

    func testMergeIntoEmptyExisting() {
        let new = [
            EventSerializerEngine.EventEntry(name: "event1", serialID: "ABC", value: nil)
        ]
        let merged = EventSerializerEngine.merge(existing: [], new: new)
        XCTAssertEqual(merged, new)
    }

    func testMergeAppendsNonOverlappingEntries() {
        let existing = EventSerializerEngine.parse("event1,event2=5")
        let new = EventSerializerEngine.parse("event3:XYZ")
        let merged = EventSerializerEngine.merge(existing: existing, new: new)
        XCTAssertEqual(EventSerializerEngine.format(merged), "event1,event2=5,event3:XYZ")
    }

    func testMergeNewWinsOnConflict() {
        // existing has event1 as a plain counter; new specifies it serialised.
        // Action intent wins.
        let existing = EventSerializerEngine.parse("event1,event2=5")
        let new = EventSerializerEngine.parse("event1:NEW-ID")
        let merged = EventSerializerEngine.merge(existing: existing, new: new)
        // Should keep event1 in its original position with the overridden form.
        XCTAssertEqual(EventSerializerEngine.format(merged), "event1:NEW-ID,event2=5")
    }

    func testMergePreservesExistingPositionOnOverride() {
        // Order of existing events should be retained even when overridden.
        let existing = EventSerializerEngine.parse("eventA,eventB,eventC")
        let new = EventSerializerEngine.parse("eventB:OVERRIDE")
        let merged = EventSerializerEngine.merge(existing: existing, new: new)
        XCTAssertEqual(EventSerializerEngine.format(merged), "eventA,eventB:OVERRIDE,eventC")
    }

    func testMergeIntoStringConvenience() {
        let result = EventSerializerEngine.mergeIntoString(
            existing: "event1,event2=5",
            newEntries: [
                EventSerializerEngine.EventEntry(name: "event1", serialID: "ORD-99", value: nil),
                EventSerializerEngine.EventEntry(name: "event10", serialID: "VISITOR-A", value: nil)
            ]
        )
        XCTAssertEqual(result, "event1:ORD-99,event2=5,event10:VISITOR-A")
    }
}

// MARK: - ProductStringEngine Format Tests

final class ProductStringEngineFormatTests: XCTestCase {

    private let basicMapping = ProductStringEngine.FieldMapping(
        idSource: .objectKey("name"),
        category: .objectKey("cat"),
        quantityKey: "qty",
        unitPriceKey: "price"
    )

    func testFormatSingleProductWithAllFields() {
        let products: [ProductStringEngine.Product] = [
            ["name": "T-Shirt", "cat": "Apparel", "qty": "2", "price": "29.99"]
        ]
        let out = ProductStringEngine.format(
            products: products,
            mapping: basicMapping,
            merchEvars: [],
            merchEvents: []
        )
        XCTAssertEqual(out, "Apparel;T-Shirt;2;59.98;;")
    }

    func testFormatMultipleProductsAreCommaSeparated() {
        let products: [ProductStringEngine.Product] = [
            ["name": "T-Shirt", "cat": "Apparel", "qty": "2", "price": "29.99"],
            ["name": "Mug", "cat": "Accessories", "qty": "1", "price": "12.50"]
        ]
        let out = ProductStringEngine.format(
            products: products,
            mapping: basicMapping,
            merchEvars: [],
            merchEvents: []
        )
        XCTAssertEqual(out, "Apparel;T-Shirt;2;59.98;;,Accessories;Mug;1;12.5;;")
    }

    func testFormatSkipsProductsMissingID() {
        let products: [ProductStringEngine.Product] = [
            ["name": "T-Shirt"],
            ["cat": "Apparel"],  // no name → drop entirely
            ["name": "Mug"]
        ]
        let out = ProductStringEngine.format(
            products: products,
            mapping: ProductStringEngine.FieldMapping(
                idSource: .objectKey("name"),
                category: .objectKey("cat"),
                quantityKey: nil, unitPriceKey: nil
            ),
            merchEvars: [],
            merchEvents: []
        )
        XCTAssertEqual(out, ";T-Shirt;;;;,;Mug;;;;")
    }

    func testFormatStaticCategory() {
        let products: [ProductStringEngine.Product] = [["name": "T-Shirt"]]
        let out = ProductStringEngine.format(
            products: products,
            mapping: ProductStringEngine.FieldMapping(
                idSource: .objectKey("name"),
                category: .literal("Apparel"),
                quantityKey: nil, unitPriceKey: nil
            ),
            merchEvars: [],
            merchEvents: []
        )
        XCTAssertEqual(out, "Apparel;T-Shirt;;;;")
    }

    func testMerchandisingEvarsAppliedConditionally() {
        // eVar15 always, eVar10 only for Apparel.
        let products: [ProductStringEngine.Product] = [
            ["name": "T-Shirt", "cat": "Apparel", "color": "Blue"],
            ["name": "Mug", "cat": "Accessories", "color": "Red"]
        ]
        let evars = [
            ProductStringEngine.MerchandisingRule(
                condition: ProductStringEngine.MatchFilter(path: "cat", value: "Apparel"),
                target: "eVar10",
                valueSource: .literal("clothing_promo"),
                isBooleanEvent: false
            ),
            ProductStringEngine.MerchandisingRule(
                condition: nil,
                target: "eVar15",
                valueSource: .objectKey("color"),
                isBooleanEvent: false
            )
        ]
        let out = ProductStringEngine.format(
            products: products,
            mapping: ProductStringEngine.FieldMapping(
                idSource: .objectKey("name"),
                category: .objectKey("cat"),
                quantityKey: nil, unitPriceKey: nil
            ),
            merchEvars: evars,
            merchEvents: []
        )
        XCTAssertEqual(
            out,
            "Apparel;T-Shirt;;;;eVar10=clothing_promo|eVar15=Blue,Accessories;Mug;;;;eVar15=Red"
        )
    }

    func testCustomEventValueAndBooleanFlag() {
        let products: [ProductStringEngine.Product] = [
            ["name": "T-Shirt", "price": "29.99", "on_sale": "true"]
        ]
        let events = [
            // Plain counter, no value
            ProductStringEngine.MerchandisingRule(
                condition: nil, target: "event20",
                valueSource: .none, isBooleanEvent: false
            ),
            // Value from object
            ProductStringEngine.MerchandisingRule(
                condition: nil, target: "event50",
                valueSource: .objectKey("price"), isBooleanEvent: false
            ),
            // Boolean flag — coerces "true" to "1"
            ProductStringEngine.MerchandisingRule(
                condition: nil, target: "event30",
                valueSource: .objectKey("on_sale"), isBooleanEvent: true
            )
        ]
        let out = ProductStringEngine.format(
            products: products,
            mapping: ProductStringEngine.FieldMapping(
                idSource: .objectKey("name"),
                category: .none,
                quantityKey: nil, unitPriceKey: "price"
            ),
            merchEvars: [],
            merchEvents: events
        )
        XCTAssertEqual(out, ";T-Shirt;;29.99;event20|event50=29.99|event30=1;")
    }

    func testCustomEventNamesAggregatedAcrossRules() {
        let events = [
            ProductStringEngine.MerchandisingRule(condition: nil, target: "event20", valueSource: .none, isBooleanEvent: false),
            ProductStringEngine.MerchandisingRule(condition: nil, target: "event50", valueSource: .objectKey("price"), isBooleanEvent: false),
            // Duplicate target — should appear once in the auto-added set
            ProductStringEngine.MerchandisingRule(
                condition: ProductStringEngine.MatchFilter(path: "cat", value: "Apparel"),
                target: "event20",
                valueSource: .none, isBooleanEvent: false
            )
        ]
        XCTAssertEqual(ProductStringEngine.customEventNames(merchEvents: events), ["event20", "event50"])
    }
}

// MARK: - ProductStringEngine Sanitisation Tests

final class ProductStringEngineSanitiseTests: XCTestCase {

    func testSanitiseReplacesPipeSemiColonComma() {
        XCTAssertEqual(ProductStringEngine.sanitise("a|b;c,d"), "a~b:c.d")
    }

    func testSanitiseLeavesOtherCharsAlone() {
        XCTAssertEqual(ProductStringEngine.sanitise("hello world 123"), "hello world 123")
    }

    func testSanitiseAlsoStripsEqualsSign() {
        // = is the target/value separator inside events/evars slots. A merch
        // value like "red=primary" would otherwise mis-parse downstream.
        XCTAssertEqual(ProductStringEngine.sanitise("red=primary"), "red-primary")
    }

    func testQuantityWithCommaDoesNotBreakWireFormat() {
        // A locale-formatted quantity like "1,000" would otherwise split the
        // product string at the comma. Sanitisation collapses it to "1.000".
        let products: [ProductStringEngine.Product] = [
            ["name": "T-Shirt", "qty": "1,000", "price": "29.99"]
        ]
        let out = ProductStringEngine.format(
            products: products,
            mapping: ProductStringEngine.FieldMapping(
                idSource: .objectKey("name"),
                category: .none,
                quantityKey: "qty", unitPriceKey: "price"
            ),
            merchEvars: [], merchEvents: []
        )
        // Critical: splitting on commas must yield exactly one product entry.
        XCTAssertEqual(out.split(separator: ",").count, 1)
        XCTAssertTrue(out.contains("1.000"))
    }

    func testFormatSanitisesInjectionAttempt() {
        // A product name containing a comma must not forge a new product entry on parse.
        let products: [ProductStringEngine.Product] = [
            ["name": "Evil,Product", "qty": "1", "price": "5"]
        ]
        let out = ProductStringEngine.format(
            products: products,
            mapping: ProductStringEngine.FieldMapping(
                idSource: .objectKey("name"),
                category: .none,
                quantityKey: "qty", unitPriceKey: "price"
            ),
            merchEvars: [],
            merchEvents: []
        )
        // Splitting the output on commas must yield exactly one product entry.
        XCTAssertEqual(out.split(separator: ",").count, 1)
        XCTAssertEqual(out, ";Evil.Product;1;5;;")
    }
}

// MARK: - ProductStringEngine Price Tests

final class ProductStringEnginePriceTests: XCTestCase {

    func testTotalMultipliesQuantityAndUnitPrice() {
        XCTAssertEqual(ProductStringEngine.computeTotal(quantity: "2", unitPrice: "29.99"), "59.98")
    }

    func testTotalDropsTrailingZeros() {
        // 1 x 12.50 = 12.50 → trim trailing zero
        XCTAssertEqual(ProductStringEngine.computeTotal(quantity: "1", unitPrice: "12.50"), "12.5")
    }

    func testTotalWholeNumberHasNoDecimals() {
        XCTAssertEqual(ProductStringEngine.computeTotal(quantity: "3", unitPrice: "10"), "30")
    }

    func testTotalFallsBackToUnitPriceWhenQuantityMissing() {
        XCTAssertEqual(ProductStringEngine.computeTotal(quantity: "", unitPrice: "29.99"), "29.99")
    }

    func testTotalEmptyWhenBothMissing() {
        XCTAssertEqual(ProductStringEngine.computeTotal(quantity: "", unitPrice: ""), "")
    }
}

// MARK: - ProductStringEngine Array Extraction Tests

final class ProductStringEngineArrayExtractionTests: XCTestCase {

    func testExtractFromNativeArray() {
        let data: [String: Any] = [
            "products": [["name": "T-Shirt"], ["name": "Mug"]]
        ]
        let out = ProductStringEngine.extractProductArray(at: "products", from: data)
        XCTAssertEqual(out.count, 2)
        XCTAssertEqual(out[0]["name"] as? String, "T-Shirt")
    }

    func testExtractWrapsSingleDictInArray() {
        let data: [String: Any] = [
            "product": ["name": "T-Shirt"]
        ]
        let out = ProductStringEngine.extractProductArray(at: "product", from: data)
        XCTAssertEqual(out.count, 1)
        XCTAssertEqual(out[0]["name"] as? String, "T-Shirt")
    }

    func testExtractParsesJSONString() {
        let data: [String: Any] = [
            "products": "[{\"name\":\"T-Shirt\"},{\"name\":\"Mug\"}]"
        ]
        let out = ProductStringEngine.extractProductArray(at: "products", from: data)
        XCTAssertEqual(out.count, 2)
        XCTAssertEqual(out[1]["name"] as? String, "Mug")
    }

    func testExtractReturnsEmptyOnMalformedJSON() {
        let data: [String: Any] = [
            "products": "not json"
        ]
        // [[String: Any]] isn't Equatable; assert on count instead.
        XCTAssertEqual(ProductStringEngine.extractProductArray(at: "products", from: data).count, 0)
    }

    func testExtractFromNestedPath() {
        let data: [String: Any] = [
            "contextdata": [
                "cart": ["items": [["name": "T-Shirt"]]]
            ]
        ]
        let out = ProductStringEngine.extractProductArray(at: "contextdata.cart.items", from: data)
        XCTAssertEqual(out.count, 1)
    }
}

// MARK: - DerivedMetricEngine Tests

final class DerivedMetricEngineTests: XCTestCase {

    func testParseValidConfig() {
        let cfg = DerivedMetricEngine.parseConfig([
            "script": "return 1;",
            "filter": ["path": "action", "value": "add_to_cart"]
        ])
        XCTAssertEqual(cfg?.script, "return 1;")
        XCTAssertEqual(cfg?.filter, DerivedMetricEngine.MatchFilter(path: "action", value: "add_to_cart"))
    }

    func testParseConfigWithoutFilter() {
        let cfg = DerivedMetricEngine.parseConfig(["script": "return 'ok';"])
        XCTAssertNotNil(cfg)
        XCTAssertNil(cfg?.filter)
    }

    func testParseRejectsEmptyScript() {
        XCTAssertNil(DerivedMetricEngine.parseConfig(["script": ""]))
        XCTAssertNil(DerivedMetricEngine.parseConfig([:]))
    }

    func testParseTreatsHalfFilledFilterAsAbsent() {
        // Same forgiveness as AccumulatorEngine — a path with empty value
        // is much more often a half-filled form than "match only when empty".
        let cfg = DerivedMetricEngine.parseConfig([
            "script": "return 1;",
            "filter": ["path": "action", "value": ""]
        ])
        XCTAssertNil(cfg?.filter)
    }

    func testMatchesUnconditionalWhenFilterNil() {
        XCTAssertTrue(DerivedMetricEngine.matches(filter: nil, eventData: [:]))
    }

    func testMatchesExactValue() {
        let f = DerivedMetricEngine.MatchFilter(path: "action", value: "add_to_cart")
        XCTAssertTrue(DerivedMetricEngine.matches(filter: f, eventData: ["action": "add_to_cart"]))
        XCTAssertFalse(DerivedMetricEngine.matches(filter: f, eventData: ["action": "remove"]))
        XCTAssertFalse(DerivedMetricEngine.matches(filter: f, eventData: [:]))
    }

    func testMatchesDotNotationPath() {
        let f = DerivedMetricEngine.MatchFilter(path: "contextdata.region", value: "EU")
        XCTAssertTrue(DerivedMetricEngine.matches(
            filter: f,
            eventData: ["contextdata": ["region": "EU"]]
        ))
    }
}

// MARK: - ScriptEngine.evaluateDerivedMetric Tests

final class ScriptEngineDerivedMetricTests: XCTestCase {

    private var engine: ScriptEngine!

    override func setUp() {
        super.setUp()
        engine = ScriptEngine()
    }

    override func tearDown() {
        engine = nil
        super.tearDown()
    }

    func testReturnsStringValueFromEventAndSharedState() {
        // Mirrors the worked example from docs/derived-metric-user-guide.md.
        let outcome = engine.evaluateDerivedMetric(
            script: """
                var launches = sharedState.lifecycle.launches;
                var cart = parseFloat(event.contextdata.cart_total || 0);
                if (launches > 20 && cart > 100) return "high";
                if (launches > 5) return "medium";
                return "new";
            """,
            eventData: ["contextdata": ["cart_total": "149.99"]],
            sharedState: ["lifecycle": ["launches": 30]]
        )
        guard case .success(let v) = outcome else { return XCTFail("Expected .success") }
        XCTAssertEqual(v as? String, "high")
    }

    func testEmptyOnNullReturn() {
        let outcome = engine.evaluateDerivedMetric(
            script: "return null;",
            eventData: [:], sharedState: [:]
        )
        if case .empty = outcome { return }
        XCTFail("Expected .empty")
    }

    func testEmptyOnException() {
        // Fail-open: a thrown error becomes .empty so the caller can skip
        // without affecting other metrics. Same shape as evaluateMacro.
        let outcome = engine.evaluateDerivedMetric(
            script: "throw new Error('boom');",
            eventData: [:], sharedState: [:]
        )
        if case .empty = outcome { return }
        XCTFail("Expected .empty")
    }

    func testNumberReturnIsCoerced() {
        let outcome = engine.evaluateDerivedMetric(
            script: "return 42;",
            eventData: [:], sharedState: [:]
        )
        guard case .success(let v) = outcome else { return XCTFail("Expected .success") }
        // coerceJSValue returns NSNumber for numeric JS values.
        XCTAssertEqual((v as? NSNumber)?.intValue, 42)
    }

    func testMacroDoesNotSeeStaleEventGlobalFromPriorDerivedMetric() {
        // Regression guard for the DM → macro `event` leak. evaluateMacro now
        // clears `event` at the top so a macro that references the global
        // `event` (e.g. via copy-paste from a rule script) doesn't observe
        // the eventData bound by the most recent evaluateDerivedMetric call.
        _ = engine.evaluateDerivedMetric(
            script: "return event.contextdata.foo;",
            eventData: ["contextdata": ["foo": "leaked"]],
            sharedState: [:]
        )
        let macroOutcome = engine.evaluateMacro(
            script: "return typeof event === 'undefined' ? 'cleared' : 'leaked';",
            sharedState: [:]
        )
        guard case .success(let v) = macroOutcome else { return XCTFail("Expected macro success") }
        XCTAssertEqual(v as? String, "cleared")
    }
}
