import XCTest
@testable import Airlock

/// Runs the cross-platform parity fixtures at `<repo>/tests/parity-fixtures/cases.json`.
/// The companion Android runner is `com.maxisdigital.airlock.ParityFixturesTest`;
/// both must produce identical results.
final class ParityFixturesTests: XCTestCase {

    private static func fixturesURL() -> URL {
        // #filePath resolves to this source file at compile time, so the
        // computed repo-root is stable regardless of test invocation cwd.
        // ParityFixturesTests.swift → AirlockTests → Tests → ios → <repo>
        let thisFile = URL(fileURLWithPath: #filePath)
        let repoRoot = thisFile
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return repoRoot.appendingPathComponent("tests/parity-fixtures/cases.json")
    }

    func test_allParityCases() throws {
        let url = Self.fixturesURL()
        let data = try Data(contentsOf: url)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cases = root["cases"] as? [[String: Any]] else {
            return XCTFail("malformed fixtures JSON at \(url.path)")
        }

        XCTAssertFalse(cases.isEmpty, "parity fixture cases must not be empty")
        for c in cases {
            try runCase(c)
        }
        print("[parity] ran \(cases.count) fixture cases")
    }

    private func runCase(_ c: [String: Any]) throws {
        let id = c["id"] as? String ?? "<no-id>"
        guard let engine = c["engine"] as? String,
              let operation = c["operation"] as? String,
              let input = c["input"] as? [String: Any] else {
            return XCTFail("case \(id): malformed")
        }
        let expected = c["expected"]

        switch (engine, operation) {
        case ("lookup", "resolveValueAtPath"):
            let path = input["path"] as! String
            let data = input["data"] as! [String: Any]
            let actual = LookupEngine.resolveValueAtPath(path, in: data)
            if expected is NSNull || expected == nil {
                XCTAssertNil(actual, "case \(id)")
            } else {
                XCTAssertEqual(actual, expected as? String, "case \(id)")
            }

        case ("lookup", "matchLookupRows"):
            let sv = input["sourceValue"] as! String
            let rawRows = input["rows"] as! [[String: Any]]
            let rows: [[String: String]] = rawRows.map { row in
                var m: [String: String] = [:]
                for (k, v) in row { if let s = v as? String { m[k] = s } }
                return m
            }
            let actual = LookupEngine.matchLookupRows(sourceValue: sv, rows: rows)
            XCTAssertEqual(actual, expected as? String, "case \(id)")

        case ("lookup", "globMatch"):
            let pattern = input["pattern"] as! String
            let string = input["string"] as! String
            let actual = LookupEngine.globMatch(pattern: pattern, string: string)
            XCTAssertEqual(actual, expected as? Bool, "case \(id)")

        case ("rule", "evaluateRule"):
            let script = input["script"] as! String
            let eventData = input["event"] as! [String: Any]
            let sharedState = (input["sharedState"] as? [String: Any]) ?? [:]
            let engine = ScriptEngine()
            let outcome = engine.evaluateRule(script: script, eventData: eventData, sharedState: sharedState)
            let exp = expected as! [String: Any]
            switch exp["outcome"] as! String {
            case "suppressed":
                XCTAssertNil(outcome, "case \(id): expected suppression, got \(String(describing: outcome))")
            case "success":
                guard case .success(let dict)? = outcome else {
                    return XCTFail("case \(id): expected success, got \(String(describing: outcome))")
                }
                if let key = exp["contextdataKey"] as? String,
                   let want = exp["contextdataValue"] as? String {
                    let ctx = dict["contextdata"] as? [String: Any]
                    XCTAssertEqual(ctx?[key] as? String, want, "case \(id)")
                }
            default:
                XCTFail("case \(id): unknown expected outcome '\(exp["outcome"] ?? "?")'")
            }

        case ("accumulator", "outputValue"):
            let s = input["state"] as! [String: Any]
            var state = AccumulatorEngine.AccumulatorState()
            // NSNumber bridges to both Int and Double; check Double for numeric
            // fields so whole-number JSON values (e.g. 42) still parse.
            if let v = s["count"] as? Int { state.count = v }
            if let v = s["sum"] as? Double { state.sum = v }
            if let v = s["sampleCount"] as? Int { state.sampleCount = v }
            if let v = s["currentMax"] as? Double { state.currentMax = v }
            if let v = s["currentMin"] as? Double { state.currentMin = v }
            if let v = s["items"] as? [String] { state.items = v }
            let mode = input["mode"] as! String
            let actual = AccumulatorEngine.outputValue(state: state, mode: mode)
            XCTAssertEqual(actual, expected as? String, "case \(id)")

        default:
            XCTFail("case \(id): unhandled engine.operation '\(engine).\(operation)'")
        }
    }
}
