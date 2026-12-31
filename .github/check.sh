#!/usr/bin/env bash
# usage: .github/check.sh [lint]   lint only, or the full Mac and iPhone suite
set -euo pipefail
cd "$(dirname "$0")/.."
git ls-files -z '*.swift' | xargs -0 xcrun swift-format lint --strict
[[ "${1:-}" == lint ]] && exit 0
python3 .github/test_coverage_gate.py
python3 -B -m unittest discover -s scripts/mac-bench
swift build -c release -Xswiftc -warnings-as-errors
scripts/coverage.sh
python3 .github/coverage_gate.py export coverage-summary.json
bash .github/phone.sh
python3 .github/coverage_gate.py check coverage-summary.json
