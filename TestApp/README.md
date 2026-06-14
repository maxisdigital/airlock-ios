# Airlock Test Harness

A full-featured SwiftUI test application for the Airlock SDK extension.

## Features

- **Track State/Action Testing** - Trigger track calls with custom parameters
- **Adobe Assurance Integration** - Connect to Assurance sessions for event debugging
- **Event Log Display** - Live view of SDK events with collapsible UI
- **Lifecycle Controls** - Manual lifecycle start/pause triggers
- **Cache Management** - Clear SDK cache and restart for fresh testing
- **Launch Config Inspection** - Automatically fetches and logs Launch config and rules at startup

## Common Console Warnings (Safe to Ignore)

### "Unable to retrieve standard shared state for com.adobe.module.places"

**Cause:** Analytics extension queries all known Adobe extensions for context data. Places extension is not currently registered in this test harness.

**Impact:** None - Places location data simply won't be included in analytics hits.

**To eliminate this warning:**

1. Open `AirlockTestHarness.xcodeproj` in Xcode
2. Select the project in the navigator
3. Select the "AirlockTestHarness" target
4. Go to "Frameworks, Libraries, and Embedded Content" or "Package Dependencies" tab
5. Click the "+" button
6. Add package: `https://github.com/adobe/aepsdk-places-ios`
7. Select version 5.0.0 or later
8. In `AirlockTestHarnessApp.swift`, add:
   ```swift
   import AEPPlaces
   ```
9. Register it:
   ```swift
   let extensions: [NSObject.Type] = [
       Identity.self,
       Lifecycle.self,
       Signal.self,
       Analytics.self,
       Assurance.self,
       Places.self,  // Eliminates the warning
       Airlock.self
   ]
   ```

**Note:** The Swift file already has the import and registration code in place. You just need to add the package dependency through Xcode's UI.

### "nw_socket_set_connection_idle ... Protocol not available"

**Cause:** iOS simulator networking quirk.

**Impact:** None - does not affect analytics data collection.

### "Failed to terminate process: Error Domain=com.apple.extensionKit.errorDomain"

**Cause:** iOS simulator WebKit process management.

**Impact:** None - cosmetic error during app shutdown.

## Configuration

The app reads the Launch environment file ID from `/config.json` at the project root:

```json
{
  "launch": {
    "environment_file_id": "your-property-id/environment-id/launch-file-id"
  }
}
```

## Debug Logging

### Airlock Extension Logs

With log level set to `.debug`, you'll see:

- **📥 TRACK EVENT** - Track calls after Rules Engine enrichment
- **✅ Enriched fields (root level)** - Fields added by Launch rules at root level
- **⚠️ Warning** - When enriched fields won't be sent by Analytics
- **📤 Context data** - What will actually be sent in the Analytics hit
- **🔍 RULES EVENT** - Rules Engine activity (if configured)
- **⚙️ CONFIG RESPONSE** - SDK configuration events

### Launch Config and Rules

At app startup, the console logs:

- **[LaunchConfig]** - Full Launch property configuration JSON
- **[RulesJson]** - Downloaded rules from the rules.zip URL

These help verify what configuration and rules the SDK is using.

## Building

```bash
cd testapp
xcodebuild -project AirlockTestHarness.xcodeproj \
  -scheme AirlockTestHarness \
  -sdk iphonesimulator \
  -configuration Debug \
  build
```

Or open `AirlockTestHarness.xcodeproj` in Xcode and run normally.

## Dependencies

- **AEPCore** (includes Identity, Lifecycle, Signal, Services)
- **AEPAnalytics** - Adobe Analytics data collection
- **AEPAssurance** - Adobe Assurance debugging tool
- **Airlock** (local package) - Custom extension for JavaScript rule evaluation

## Known Issues

None currently.

## Tips

- **Clear Console** before triggering events for cleaner output
- **Use Assurance** to see the complete event timeline and network requests
- **Check Context Data** in Airlock logs to see what will be sent vs what won't
- **Clear Cache & Quit** button forces a fresh rules download on next launch
