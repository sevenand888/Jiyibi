#!/usr/bin/env bash
# P0 quality gate for 记一笔 (2026-12-22).
# Usage:
#   scripts/check.sh           # everything available on this machine
#   scripts/check.sh ios       # Swift Testing suite via xcodebuild (macOS)
#   scripts/check.sh go        # diary Go fmt/vet/test (+ govulncheck if present)
#   scripts/check.sh lint      # swift-format lint if available (ratchet: report only)
# Exit code is non-zero if any executed gate fails. Missing optional tools
# are reported as SKIP, never silently treated as pass.
set -u
cd "$(dirname "$0")/.."
fail=0
mode="${1:-all}"

run_ios() {
    if ! command -v xcodebuild >/dev/null 2>&1; then
        echo "SKIP ios: xcodebuild not found (needs macOS/Xcode)"
        return
    fi
    local dest="${SIM_DESTINATION:-}"
    if [ -z "$dest" ]; then
        local udid
        udid=$(xcrun simctl list devices available 2>/dev/null | grep -m1 "(Booted)" | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/')
        if [ -n "$udid" ]; then dest="id=$udid"; else dest="generic/platform=iOS Simulator"; fi
    fi
    echo "== ios: xcodebuild test (destination: $dest)"
    if ! xcodebuild test -parallel-testing-enabled NO -project Bookkeeping.xcodeproj -scheme Bookkeeping \
            -destination "$dest" CODE_SIGNING_ALLOWED=NO; then
        echo "FAIL ios tests"; fail=1
    fi
}

run_go() {
    if ! command -v go >/dev/null 2>&1; then
        echo "SKIP go: go toolchain not found"
        return
    fi
    echo "== go: fmt/vet/test (server/diary)"
    (
        cd server/diary || exit 1
        unformatted=$(gofmt -l .)
        if [ -n "$unformatted" ]; then echo "gofmt needed:"; echo "$unformatted"; exit 1; fi
        go vet ./... && go test ./...
    ) || { echo "FAIL go checks"; fail=1; }
    if command -v sqlc >/dev/null 2>&1; then
        echo "== go: sqlc generated code in sync"
        (cd server/diary && sqlc diff) || { echo "FAIL sqlc diff (run: cd server/diary && sqlc generate)"; fail=1; }
    else
        echo "SKIP sqlc diff: sqlc not installed"
    fi
    if command -v govulncheck >/dev/null 2>&1; then
        echo "== go: govulncheck"
        (cd server/diary && govulncheck ./...) || { echo "FAIL govulncheck"; fail=1; }
    else
        echo "SKIP govulncheck: not installed"
    fi
    if command -v staticcheck >/dev/null 2>&1; then
        echo "== go: staticcheck"
        (cd server/diary && staticcheck ./...) || { echo "FAIL staticcheck"; fail=1; }
    else
        echo "SKIP staticcheck: not installed"
    fi
}

run_lint() {
    # Ratchet mode: report only, never reformats the tree. Counts are
    # tracked in the P0/P1 state file; new code must not raise them.
    if command -v swift-format >/dev/null 2>&1; then
        echo "== lint: swift-format lint (report only)"
        swift-format lint --recursive App Tests 2>&1 | tail -5
        echo "swift-format diagnostics: $(swift-format lint --recursive App Tests 2>&1 | grep -c 'warning:' || true)"
    elif command -v xcrun >/dev/null 2>&1 && xcrun --find swift-format >/dev/null 2>&1; then
        echo "== lint: xcrun swift-format lint (report only)"
        xcrun swift-format lint --recursive App Tests 2>&1 | tail -5
        echo "swift-format diagnostics: $(xcrun swift-format lint --recursive App Tests 2>&1 | grep -c 'warning:' || true)"
    else
        echo "SKIP lint: swift-format not found"
    fi
    if command -v swiftlint >/dev/null 2>&1; then
        echo "== lint: swiftlint (report only)"
        swiftlint lint --quiet App Tests 2>&1 | tail -5
    else
        echo "SKIP swiftlint: not installed"
    fi
}

case "$mode" in
    ios) run_ios ;;
    go) run_go ;;
    lint) run_lint ;;
    all) run_ios; run_go; run_lint ;;
    *) echo "unknown mode: $mode (ios|go|lint|all)"; exit 2 ;;
esac

if [ "$fail" -ne 0 ]; then echo "CHECK FAILED"; exit 1; fi
echo "CHECK OK"
