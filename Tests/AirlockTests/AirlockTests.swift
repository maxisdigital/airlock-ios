import XCTest
import JavaScriptCore
@testable import Airlock

final class AirlockTests: XCTestCase {
    func testExtensionVersion() {
        XCTAssertEqual(Airlock.extensionVersion, "0.3.4")
    }
}

// MARK: - Data Element Evaluation Tests

/// Tests the JavaScript evaluation patterns used by Airlock's data element resolution.
/// Uses a sandboxed JSContext matching Airlock's `makeJSContext()` implementation.
final class DataElementEvaluationTests: XCTestCase {

    private var ctx: JSContext!

    override func setUp() {
        super.setUp()
        ctx = makeSandboxedContext()
    }

    override func tearDown() {
        ctx = nil
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeSandboxedContext() -> JSContext {
        let ctx = JSContext()! // swiftlint:disable:this force_unwrapping
        ctx.evaluateScript("""
        Object.defineProperty(Object.prototype, 'constructor', {
            value: undefined, writable: false, configurable: false
        });
        Object.freeze(Object.prototype);
        Object.freeze(Array.prototype);
        Object.freeze(String.prototype);
        Object.freeze(Number.prototype);
        Object.freeze(Boolean.prototype);
        Object.freeze(Date.prototype);
        Object.freeze(RegExp.prototype);
        Object.freeze(Error.prototype);
        Object.freeze(Function.prototype);
        delete Object.getPrototypeOf;
        delete Object.setPrototypeOf;
        delete Object.defineProperty;
        delete Object.defineProperties;
        delete Object.getOwnPropertyDescriptor;
        delete Object.getOwnPropertyDescriptors;
        delete Object.freeze;
        delete Object.seal;
        delete Object.preventExtensions;
        var eval = undefined;
        var Function = undefined;
        var setTimeout = undefined;
        var setInterval = undefined;
        var setImmediate = undefined;
        """)
        ctx.exception = nil
        return ctx
    }

    /// Evaluates a data element script in the same IIFE pattern Airlock uses.
    /// Returns the raw JSValue result.
    private func evaluateDataElement(_ script: String, sharedState: [String: Any] = [:]) -> JSValue? {
        ctx.setObject(sharedState, forKeyedSubscript: "sharedState" as NSString)
        ctx.exception = nil
        let wrapped = "(function(sharedState) { \(script) })(sharedState);"
        return ctx.evaluateScript(wrapped)
    }

    // MARK: - Return Type Tests

    func testReturnsString() {
        let result = evaluateDataElement("return 'hello';")
        XCTAssertEqual(result?.toString(), "hello")
    }

    func testReturnsNumber() {
        let result = evaluateDataElement("return 42;")
        XCTAssertEqual(result?.toInt32(), 42)
    }

    func testReturnsBoolean() {
        let result = evaluateDataElement("return true;")
        XCTAssertTrue(result?.toBool() == true)
    }

    func testReturnsComputedString() {
        let result = evaluateDataElement("return 'v' + '1.0';")
        XCTAssertEqual(result?.toString(), "v1.0")
    }

    func testReturnsNullWhenNoReturn() {
        let result = evaluateDataElement("var x = 1;")
        XCTAssertTrue(result?.isUndefined == true)
    }

    func testReturnsExplicitNull() {
        let result = evaluateDataElement("return null;")
        XCTAssertTrue(result?.isNull == true)
    }

    // MARK: - SharedState Access Tests

    func testAccessesSharedStateString() {
        let state: [String: Any] = ["identity": ["mid": "ECID-123"]]
        let result = evaluateDataElement(
            "return sharedState.identity && sharedState.identity.mid;",
            sharedState: state
        )
        XCTAssertEqual(result?.toString(), "ECID-123")
    }

    func testAccessesSharedStateNumber() {
        let state: [String: Any] = [
            "lifecycle": ["lifecyclecontextdata": ["launches": 5]]
        ]
        let result = evaluateDataElement(
            "var l = sharedState.lifecycle && sharedState.lifecycle.lifecyclecontextdata; return l && l.launches;",
            sharedState: state
        )
        XCTAssertEqual(result?.toInt32(), 5)
    }

    func testComputesValueFromSharedState() {
        let state: [String: Any] = [
            "lifecycle": ["lifecyclecontextdata": ["launches": 5]]
        ]
        let result = evaluateDataElement(
            """
            var launches = sharedState.lifecycle
              && sharedState.lifecycle.lifecyclecontextdata
              && sharedState.lifecycle.lifecyclecontextdata.launches;
            return launches > 3 ? "returning" : "new";
            """,
            sharedState: state
        )
        XCTAssertEqual(result?.toString(), "returning")
    }

    func testNewUserSegment() {
        let state: [String: Any] = [
            "lifecycle": ["lifecyclecontextdata": ["launches": 1]]
        ]
        let result = evaluateDataElement(
            """
            var launches = sharedState.lifecycle
              && sharedState.lifecycle.lifecyclecontextdata
              && sharedState.lifecycle.lifecyclecontextdata.launches;
            return launches > 3 ? "returning" : "new";
            """,
            sharedState: state
        )
        XCTAssertEqual(result?.toString(), "new")
    }

    func testEmptySharedStateDoesNotCrash() {
        let result = evaluateDataElement(
            "return sharedState.lifecycle ? 'found' : 'missing';",
            sharedState: [:]
        )
        XCTAssertEqual(result?.toString(), "missing")
    }

    // MARK: - No Event Parameter

    func testEventIsNotAvailable() {
        let result = evaluateDataElement("return typeof event;")
        XCTAssertEqual(result?.toString(), "undefined")
    }

    // MARK: - Error Handling

    func testScriptErrorSetsException() {
        _ = evaluateDataElement("throw new Error('test error');")
        XCTAssertNotNil(ctx.exception)
    }

    func testUndefinedPropertyAccessReturnsUndefined() {
        let result = evaluateDataElement("return sharedState.nonexistent.deep.path;")
        // Accessing .deep on undefined throws — exception should be set
        XCTAssertNotNil(ctx.exception)
    }

    func testSafePropertyAccessReturnsUndefined() {
        let result = evaluateDataElement(
            "return sharedState.nonexistent && sharedState.nonexistent.deep;"
        )
        XCTAssertNil(ctx.exception)
        XCTAssertTrue(result?.isUndefined == true)
    }

    // MARK: - Sandbox Enforcement

    func testEvalIsBlocked() {
        let result = evaluateDataElement("return typeof eval;")
        XCTAssertEqual(result?.toString(), "undefined")
    }

    func testFunctionConstructorIsBlocked() {
        let result = evaluateDataElement("return typeof Function;")
        XCTAssertEqual(result?.toString(), "undefined")
    }

    func testPrototypePollutionFails() {
        _ = evaluateDataElement("({}).__proto__.polluted = true;")
        let check = evaluateDataElement("return ({}).polluted;")
        XCTAssertTrue(check?.isUndefined == true)
    }

    func testConstructorChainIsBlocked() {
        let result = evaluateDataElement("return ({}).constructor;")
        XCTAssertTrue(result?.isUndefined == true)
    }

    func testSetTimeoutIsBlocked() {
        let result = evaluateDataElement("return typeof setTimeout;")
        XCTAssertEqual(result?.toString(), "undefined")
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
