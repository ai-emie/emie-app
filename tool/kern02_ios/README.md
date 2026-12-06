# KERN-02: native iOS restart check

This local check uses an isolated simulator, the actual app and iOS secure
storage, and a synthetic HTTP server bound to `127.0.0.1:8018`. It sends one
synthetic chat message, interrupts its response and checks the same visible
action before and after terminating and launching the installed app. It does
not use an external backend. It is not a release or device test.

Prerequisites: macOS, Xcode and an available iOS simulator runtime, the
project's installed Flutter/iOS dependencies, and Ruby `xcodeproj` (as used
by `tool/beta_b3/ios_reset_ui/create_project.rb`). Do not install or update
dependencies as part of this test. Use a new simulator and a new private
directory directly under `/private/tmp`; the fake server rejects other
locations and refuses an occupied port. Set the following variables to the
new, owned resources and run from the Flutter repository root:

```sh
KERN02_TMP=/private/tmp/emie-kern02-unique-run
KERN02_SIM=YOUR_NEW_SIMULATOR_UDID
mkdir -m 700 "$KERN02_TMP"
/usr/bin/python3 -I -B tool/beta_b3/ios_build_config.py --local-port 8018 --output "$KERN02_TMP/Info-Local.plist"
/usr/bin/python3 -I -B tool/kern02_ios/synthetic_backend.py --evidence-dir "$KERN02_TMP"
```

Leave the synthetic server running in its own terminal. In another terminal,
build and install once on the owned, booted simulator:

```sh
xcodebuild -workspace ios/Runner.xcworkspace -scheme Runner -configuration Debug -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' -derivedDataPath "$KERN02_TMP/AppBuild" -disableAutomaticPackageResolution INFOPLIST_FILE="$KERN02_TMP/Info-Local.plist" FLUTTER_BUILD_MODE=debug DART_DEFINES=RU1JRV9MT0NBTD10cnVl,RU1JRV9MT0NBTF9QT1JUPTgwMTg= 'SWIFT_ACTIVE_COMPILATION_CONDITIONS=DEBUG EMIE_LOCAL' CODE_SIGN_IDENTITY=- CODE_SIGNING_ALLOWED=YES build
xcrun simctl install "$KERN02_SIM" "$KERN02_TMP/AppBuild/Build/Products/Debug-iphonesimulator/Runner.app"
ruby tool/beta_b3/ios_reset_ui/create_project.rb "$KERN02_TMP/PendingUI.xcodeproj" "$PWD/tool/kern02_ios/PendingRestartUITests.swift"
xcodebuild -project "$KERN02_TMP/PendingUI.xcodeproj" -scheme RecoveryUI -configuration Debug -destination "platform=iOS Simulator,id=$KERN02_SIM" -derivedDataPath "$KERN02_TMP/UIBuild" -disableAutomaticPackageResolution CODE_SIGN_IDENTITY=- CODE_SIGNING_ALLOWED=YES build-for-testing
xcodebuild -project "$KERN02_TMP/PendingUI.xcodeproj" -scheme RecoveryUI -configuration Debug -destination "platform=iOS Simulator,id=$KERN02_SIM" -derivedDataPath "$KERN02_TMP/UIBuild" -resultBundlePath "$KERN02_TMP/PendingUI.xcresult" -disableAutomaticPackageResolution CODE_SIGN_IDENTITY=- CODE_SIGNING_ALLOWED=YES -only-testing:RecoveryUI/PendingRestartUITests/testNativePendingSurvivesProcessRestart test-without-building > "$KERN02_TMP/ui-test.log" 2>&1
/usr/bin/python3 -I -B tool/kern02_ios/verify_evidence.py --ui-log "$KERN02_TMP/ui-test.log" --transport-log "$KERN02_TMP/requests.jsonl"
```

The app must not be reinstalled, its storage cleared, or an action injected
between the two app launches. The test log reports the termination PID and
the action at each transition. Independently observe the exact installed
bundle process to establish the replacement PID; the event verifier checks
UI/transport identity and ordering, not simulator identity or storage type.
Inspect the test and verifier exit codes as well as their output. At the end,
stop the owned server and remove only the owned simulator and temporary
directory after saving any required sanitized evidence.

Offline checks for the fixture and event verifier:

```sh
/usr/bin/python3 -I -B tool/kern02_ios/test_synthetic_backend.py -v
/usr/bin/python3 -I -B tool/kern02_ios/test_verify_evidence.py -v
```
