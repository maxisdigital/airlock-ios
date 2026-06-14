#!/bin/bash
# Script to add AEPPlaces package to the test harness project
# Run this from the Airlock root directory

set -e

echo "Adding AEPPlaces package dependency to AirlockTestHarness..."

# Open Xcode project
open testapp/AirlockTestHarness.xcodeproj

cat << 'EOF'

==========================================
MANUAL STEPS REQUIRED IN XCODE:
==========================================

1. Wait for Xcode to open
2. In the Project Navigator, select "AirlockTestHarness" (blue icon)
3. Select the "AirlockTestHarness" target
4. Click the "General" or "Frameworks, Libraries, and Embedded Content" tab
5. Scroll down and click the "+" button under "Frameworks, Libraries, and Embedded Content"
6. Click "Add Package Dependency..."
7. Enter: https://github.com/adobe/aepsdk-places-ios
8. Click "Add Package"
9. Select version 5.0.0 or later
10. Click "Add Package" again

Then in the Swift file (AirlockTestHarnessApp.swift):

11. Add this import:
    import AEPPlaces

12. Add Places.self to the extensions array:
    let extensions: [NSObject.Type] = [
        Identity.self,
        Lifecycle.self,
        Signal.self,
        Analytics.self,
        Assurance.self,
        Places.self,  // <-- Add this line
        Airlock.self
    ]

13. Build and run - the warning will be gone!

==========================================

EOF

echo "Xcode should now be open. Follow the instructions above."
