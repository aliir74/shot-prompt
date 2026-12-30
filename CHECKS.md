# Repository checks

Run `bash .github/check.sh` on macOS with Xcode and Python 3. Use `bash .github/check.sh lint` for formatting only.

- Swift Format checks every tracked Swift file against `.swift-format`.
- The Mac release build and the package tests treat compiler warnings as errors.
- `coverage_gate.py` requires 100% of executable lines and functions in `Sources`, `Shared`, the Mac app and the iOS app and extension. A file with no data fails.

CI builds once. The `quality` job reads the report from `test`, which adds iOS data from `PhoneTests`. A local run has no iOS data, so its gate reports those files as missing.

Swift emits no branch counters. LLVM regions must reach 100% for Swift package targets. Xcode’s iOS reports only supply lines and functions. There is no type coverage metric. The Swift, Python and shell files in `scripts` have no coverage.
