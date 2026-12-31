#!/usr/bin/env bash
# Add PhoneTests coverage to the Mac report produced by coverage_gate.py export.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/shot-phone.XXXXXX")
derived="$PWD/.build/phone"
xcodebuild -project Apps/iOS/ShotPrompt.xcodeproj -scheme ShotPrompt \
  -derivedDataPath "$derived" -configuration Release -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO SWIFT_TREAT_WARNINGS_AS_ERRORS=YES build
swift scripts/check-share.swift
# Hosts can have runtimes for several Xcode versions. Use the selected SDK's iOS family.
sdk=$(xcrun --sdk iphonesimulator --show-sdk-version)
simulator=$(xcrun simctl list devices available --json | jq -r --arg major "${sdk%%.*}" '
  [.devices | to_entries[]
   | select(.key | startswith("com.apple.CoreSimulator.SimRuntime.iOS-\($major)-"))
   | .value[] | select(.deviceTypeIdentifier | contains(".iPhone-"))]
  | sort_by(.state != "Booted") | .[0].udid // empty')
if [[ -z "$simulator" ]]; then
  echo "::error::No available iPhone simulator for the iOS $sdk SDK"
  xcrun simctl list devices available
  exit 1
fi
echo "Running PhoneTests on $simulator with the iOS $sdk SDK"
xcrun simctl list runtimes
xcodebuild -project Apps/iOS/ShotPrompt.xcodeproj -scheme PhoneTests \
  -derivedDataPath "$derived" -sdk iphonesimulator -destination "platform=iOS Simulator,id=$simulator" \
  SWIFT_TREAT_WARNINGS_AS_ERRORS=YES -parallel-testing-enabled NO -enableCodeCoverage YES \
  -resultBundlePath "$work/PhoneTests.xcresult" test
python3 .github/coverage_gate.py xcode coverage-summary.json "$work/PhoneTests.xcresult"
