# Repository checks

Run `bash .github/check.sh` on macOS with Xcode, an iPhone simulator matching the SDK major version, jq and Python 3.9+. Use `bash .github/check.sh lint` for formatting only.

- Swift Format checks every tracked Swift file against `.swift-format`.
- The Mac release build and the package tests treat compiler warnings as errors.
- `coverage_gate.py` requires 100% of executable lines and functions in `Sources`, `Shared`, the Mac app and the iOS app and extension. A file with no data fails.

`LiveTests` use the real screen, clipboard, keyboard events, Accessibility and System Settings. They run only on GitHub's throwaway Macs and are skipped on yours, so a local gate lists the lines they cover as missed. GitHub's result decides. Every other test keeps to temporary files, private clipboards and windows that never open.

One path is untested on any Xcode: the user accepting `CaptureIntent.confirm`, because only Shortcuts can finish it. Tests reach the call and its refusal. Xcode 26 and later report the lines after it as missed, so expect the gate to fail there when the runner moves to that version.

`PhoneTests` run inside `PhoneTestHost`, an empty app that gives SwiftUI a real screen. It never ships.

The `quality` job reuses the coverage report from `test`, which adds iOS data from `PhoneTests`. The local check runs the same iOS release build and simulator tests via `bash .github/phone.sh` before enforcing the combined gate.

Swift emits no branch counters. LLVM regions must reach 100% for Swift package targets. Xcode’s iOS reports only supply lines and functions. There is no type coverage metric. The Swift, Python and shell files in `scripts` have no coverage.
