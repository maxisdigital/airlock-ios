# Changelog

All notable changes to **Airlock for iOS** are documented here. Format follows [Keep a Changelog 1.1.0](https://keepachangelog.com/en/1.1.0/) and the project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

> **Pre-1.0 note:** While Airlock is in Public Beta, minor-version bumps may carry breaking schema changes. We aim to call those out under **Changed** and **Removed** explicitly. Patch versions are non-breaking.

## [Unreleased]

## [0.3.17] - 2026-06-23

### Fixed
- Rule mode: array returns are now **suppressed** instead of dispatched, bringing iOS into parity with Android and §2 of the evaluation contract. Previously `JSValue.toDictionary()` coerced a returned array into a numeric-keyed dictionary (`{"0":…, "1":…}`) and dispatched it as an unusable event payload; `evaluateRule` now short-circuits on `jsResult.isArray` and suppresses the event. Scripts that returned an array and relied on the dispatched numeric-keyed payload (none known) will now see the event suppressed.

## [0.3.16] - 2026-06-10

### Fixed
- Derived Metric: event-leak between rules (script's `event` reference is now a per-evaluation snapshot, not the cached one)
- Derived Metric: reserved-name guard — metric names that collide with reserved contextdata keys (`airlock`, `airlock_type`, `airlock.status`, `airlock.error`, `&&events`, `&&products`) are now rejected at resolution time
- Derived Metric: per-entry error tolerance — one misbehaving metric no longer aborts the rest

## [0.3.15] - 2026-06-10

### Added
- **Derived Metric** data element type. JavaScript snippet that runs per-event, returns one value, written to both `event.contextdata[<name>]` and `sharedState.airlock.<name>`. Closes the gap between macros (config-load-only), lookup tables (no conditional logic), and accumulators (state-only) — and skips the Rule B plumbing the other types need.
- `DerivedMetricEngine` Swift implementation
- Adobe Launch configuration view and data element view for Derived Metric
- User guide: `docs/derived-metric-user-guide.md`

## [0.3.14] - 2026-06-09

### Fixed
- Product String Builder code review fixes — improved field-mapping validation and merchandising rule edge cases

## [0.3.13] - 2026-06-09

### Added
- **Product String Builder** action type. Constructs Adobe Analytics `&&products` wire format from structured product arrays. Supports field mapping (id, category, quantity, price), merchandising eVars and events, and reserved-character sanitisation.
- `ProductStringEngine` Swift implementation
- `buildProductString(opts)` JS sandbox global helper
- User guide: `docs/product-string-user-guide.md`

## [0.3.12] - 2026-06-08

### Fixed
- Test sandbox de-duplication code review fixes
- collect_distinct delimiter code review fixes

## [0.3.11] - 2026-06-08

### Added
- Configurable delimiter for `collect_distinct` accumulator mode (default `|`)

### Changed
- `DataElementEvaluationTests` now exercise the production sandbox script directly via `ScriptEngine`, eliminating a duplicated copy of the sandbox setup that had drifted in earlier MRs

## [0.3.10] - 2026-06-07

### Fixed
- Set Serialized Events code review fixes
- Cleaned up dead `onIdSourceChange` code path in the Launch view

## [0.3.9] - 2026-06-07

### Added
- **Set Serialized Events** action type. Parse, merge, and format Adobe Analytics `&&events` wire format with deduplication-friendly serial IDs.
- `EventSerializerEngine` Swift implementation — parse, format, merge entries
- `serializeEvent(name, serialID, value)` JS sandbox global helper
- Serial ID format: 20-character alphanumeric (13-digit ms epoch prefix + 7 random chars). Replaces UUID-based IDs.
- User guide: `docs/set-serialized-events-user-guide.md`

## [0.3.8] - 2026-06-04

### Added
- **Accumulator** data element type (#33). Modes: `count`, `sum`, `average`, `max`, `min`, `collect_distinct`. Persistence scopes: `session` and `user` (UserDefaults-backed). Filter-gated increment/decrement.
- `reset-accumulators` action type — zero one-or-more named accumulators and re-publish shared state
- `upload-airlock-extension` Claude Code skill for automating Adobe Launch uploads via `@adobe/reactor-uploader`

### Changed
- **Renamed**: "Session Accumulator" data element type renamed to **Accumulator**. The original name implied session-only persistence; the type actually supports both session- and user-scoped persistence, so the more general name fits better.

### Fixed
- Multiple accumulator engine bugs flagged during review (off-by-one in moving average, decrement ordering, persistence key collisions)

## [0.3.6] - 2026-05-28

### Added
- **Custom Code** data element type for the Launch extension (#1)

### Changed
- Bumped Launch extension version to 0.3.6 to align with iOS extension versioning

## [0.3.0] - [0.3.5] — Foundation period

Functional iOS extension shipped over a handful of internal-only iterations. Highlights:

### Added
- iOS extension conforming to `AEPCore.Extension` protocol
- Sandboxed JavaScript evaluation via `JavaScriptCore` (`ScriptEngine`)
- 2-second wall-clock timeout for runaway scripts
- Event caching keyed by event UUID (capacity 50, FIFO eviction)
- Rules engine response listener handling `evaluate-rules` consequences
- **Macro** and **Lookup Table** data element types
- Shared state collection and publication
- Adobe Launch extension manifest, configuration view, and rule action view
- iOS test harness (SwiftUI) with Adobe Assurance integration

## [0.2.1] - 2026-05-13

### Added
- Initial public preview of iOS extension and Launch extension skeleton
- Debug logging with `🚀` prefix on iOS-side log lines

[Unreleased]: https://github.com/maxisdigital/airlock-ios/compare/v0.3.16...HEAD
[0.3.16]: https://github.com/maxisdigital/airlock-ios/releases/tag/v0.3.16
[0.3.15]: https://github.com/maxisdigital/airlock-ios/releases/tag/v0.3.15
[0.3.14]: https://github.com/maxisdigital/airlock-ios/releases/tag/v0.3.14
[0.3.13]: https://github.com/maxisdigital/airlock-ios/releases/tag/v0.3.13
[0.3.12]: https://github.com/maxisdigital/airlock-ios/releases/tag/v0.3.12
[0.3.11]: https://github.com/maxisdigital/airlock-ios/releases/tag/v0.3.11
[0.3.10]: https://github.com/maxisdigital/airlock-ios/releases/tag/v0.3.10
[0.3.9]: https://github.com/maxisdigital/airlock-ios/releases/tag/v0.3.9
[0.3.8]: https://github.com/maxisdigital/airlock-ios/releases/tag/v0.3.8
[0.3.6]: https://github.com/maxisdigital/airlock-ios/releases/tag/v0.3.6
[0.3.0]: https://github.com/maxisdigital/airlock-ios/releases/tag/v0.3.0
[0.2.1]: https://github.com/maxisdigital/airlock-ios/releases/tag/v0.2.1
