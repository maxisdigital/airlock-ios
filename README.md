# Airlock for iOS

![Status](https://img.shields.io/badge/status-public%20beta-orange)
[![Build](https://github.com/maxisdigital/airlock-ios/actions/workflows/test.yml/badge.svg)](https://github.com/maxisdigital/airlock-ios/actions/workflows/test.yml)
[![Swift Versions](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fmaxisdigital%2Fairlock-ios%2Fbadge%3Ftype%3Dswift-versions)](https://swiftpackageindex.com/maxisdigital/airlock-ios)
[![Platforms](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fmaxisdigital%2Fairlock-ios%2Fbadge%3Ftype%3Dplatforms)](https://swiftpackageindex.com/maxisdigital/airlock-ios)
![License](https://img.shields.io/badge/license-Apache%202.0-blue)

JavaScript rules engine for [Adobe Experience Platform Mobile SDK](https://developer.adobe.com/client-sdks/home/) events. Drop-in extension that lets [Adobe Launch (Tags)](https://experienceleague.adobe.com/en/docs/experience-platform/tags/home) authors enrich, mutate, suppress, or pass through `trackState` / `trackAction` payloads with on-device JavaScript — no app rebuild required.

Part of the [Mission Control](https://www.maxisdigital.com.au/) suite, developed by **Maxis Digital**.

## What "Public Beta" means

The cross-platform behavioural contract is stable — iOS and Android parity is tested with shared fixtures, and the API surface is small. We're using a Beta tag because:

- **Pre-1.0 SemVer**: minor-version bumps may include breaking changes. Each release's breaking changes are listed in [CHANGELOG.md](CHANGELOG.md).
- **Schema may still move**: the `rules.json` format and Launch UI surface are settled but not frozen.
- **Production use is at your own risk** — we recommend pinning to an exact version and testing in non-production first.

Once we cut 1.0, breaking changes will be reserved for major version bumps.

## Install (Swift Package Manager)

In Xcode → File → Add Packages…:

```
https://github.com/maxisdigital/airlock-ios
```

Or in `Package.swift`:

```swift
.package(url: "https://github.com/maxisdigital/airlock-ios", from: "0.3.16")
```

Add `Airlock` to the dependencies of any target that needs it.

## Register at app launch

```swift
import AEPCore
import AEPIdentity
import AEPLifecycle
import AEPAnalytics
import AEPAssurance
import Airlock

MobileCore.registerExtensions([
    Identity.self,
    Lifecycle.self,
    Analytics.self,
    Assurance.self,
    Airlock.self,
]) {
    MobileCore.configureWith(appId: "<your-launch-app-id>")
    MobileCore.lifecycleStart(additionalContextData: nil)
}
```

That's it. Authoring of rules, macros, lookup tables, accumulators, and derived metrics happens entirely in the Adobe Launch UI.

## Sample app

[`TestApp/`](TestApp/) is a runnable SwiftUI harness with Assurance pre-wired. Copy `TestApp/config.example.json` to `TestApp/config.json`, fill in your Launch environment file ID, open the Xcode project, and run.

## Documentation

- Full documentation site: <https://airlock.maxisdev.com>
- [Integration Brief Template](https://airlock.maxisdev.com/integration-brief/) — consultant ↔ developer handoff
- [API Reference](https://airlock.maxisdev.com/api-reference/)
- [Troubleshooting](https://airlock.maxisdev.com/troubleshooting/)

## Architecture in 30 seconds

1. App calls `MobileCore.track(action:data:)` or `MobileCore.track(state:data:)`.
2. AEP EventHub routes the event; Airlock caches it.
3. An Adobe Launch rule with the **Evaluate JavaScript Rules** action fires; Airlock runs the script in a sandboxed `JavaScriptCore` context with `event` and `sharedState` available.
4. Script return value → enriched event dispatched as `Airlock Processed Track` (or suppressed if `null`/`undefined`).
5. A downstream Launch rule picks up the enriched event and sends it to Analytics.

See [How It Works](https://airlock.maxisdev.com/how-it-works/) for the full mechanism and the two-rule pattern.

## Contributing

We develop on a private GitLab instance and mirror releases here. Bug reports and discussions are very welcome via [Issues](https://github.com/maxisdigital/airlock-ios/issues) and [Discussions](https://github.com/maxisdigital/airlock-ios/discussions).

Pull requests opened on GitHub will be closed with a polite redirect. If you'd like to contribute code, contact <airlock@maxisdev.com> and we'll add you as a user on the GitLab instance.

## Licence

Apache 2.0. See [LICENSE](LICENSE).
