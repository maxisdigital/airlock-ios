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
