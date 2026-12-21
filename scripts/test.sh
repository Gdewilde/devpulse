#!/bin/bash
# test.sh — Run the DevPulse unit tests.
#
# With Xcode, this runs `swift test`. With only the Command Line Tools there
# is no XCTest, so `swift test` fails. Then this script builds the tests
# against a small XCTest stand-in (scripts/xctest-shim) and runs them.
#
# Usage: scripts/test.sh [filter]   filter: part of a class or test name
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/DevPulse"
FILTER="${1:-}"

if [[ -z "${DEVPULSE_SHIM:-}" ]] && xcrun --find xctest &>/dev/null; then
    cd "$SRC"
    export DEVPULSE_NO_LOG=1
    exec swift test ${FILTER:+--filter "$FILTER"}
fi

OUT="$SRC/.build/shim-tests"
mkdir -p "$OUT"
SDK="$(xcrun --show-sdk-path)"

echo "Building the XCTest stand-in..."
swiftc -parse-as-library -emit-library -static -emit-module \
    -module-name XCTest -sdk "$SDK" \
    -emit-module-path "$OUT/XCTest.swiftmodule" \
    "$ROOT/scripts/xctest-shim/XCTest.swift" -o "$OUT/libXCTest.a"

echo "Building DevPulse for tests..."
# The app's @main becomes DevPulse_main, so the test runner has its own main.
swiftc -parse-as-library -emit-library -static -emit-module -enable-testing -Onone \
    -module-name DevPulse -sdk "$SDK" \
    -Xfrontend -entry-point-function-name -Xfrontend DevPulse_main \
    -emit-module-path "$OUT/DevPulse.swiftmodule" \
    "$SRC"/Sources/*.swift -o "$OUT/libDevPulse.a"

# One XCTRunTest call for each `func testX()` in each XCTestCase class.
MAIN="$OUT/main.swift"
{
    echo "import XCTest"
    echo "@testable import DevPulse"
    echo "import Foundation"
    echo "let filter = CommandLine.arguments.dropFirst().first ?? \"\""
    echo "var ran = 0"
    awk '
        /^[[:space:]]*(final[[:space:]]+)?class[[:space:]]+[A-Za-z0-9_]+[[:space:]]*:[[:space:]]*XCTestCase/ {
            match($0, /class[[:space:]]+[A-Za-z0-9_]+/)
            cls = substr($0, RSTART + 6, RLENGTH - 6); gsub(/[[:space:]]/, "", cls)
        }
        /^[[:space:]]*func[[:space:]]+test[A-Za-z0-9_]*\(\)/ && cls != "" {
            match($0, /test[A-Za-z0-9_]*/)
            name = substr($0, RSTART, RLENGTH)
            t = ($0 ~ /throws/) ? "try " : ""
            printf "if filter.isEmpty || \"%s.%s\".contains(filter) { XCTRunTest(%s.self, \"%s\") { %s$0.%s() }; ran += 1 }\n", cls, name, cls, name, t, name
        }
    ' "$SRC"/Tests/*.swift
    cat <<'EOF'
let failed = Set(XCTestRun.failures.map(\.test))
for f in XCTestRun.failures {
    print("FAIL \(f.test)  \((f.file as NSString).lastPathComponent):\(f.line)  \(f.message)")
}
for sk in XCTestRun.skipped { print("SKIP \(sk)") }
print("\(ran) tests, \(failed.count) failed, \(XCTestRun.failures.count) failed assertions\(XCTestRun.skipped.isEmpty ? "" : ", \(XCTestRun.skipped.count) skipped")")
exit(failed.isEmpty && ran > 0 ? 0 : 1)
EOF
} > "$MAIN"

echo "Building the test runner..."
swiftc -Onone -sdk "$SDK" -I "$OUT" -L "$OUT" -lXCTest -lDevPulse -lsqlite3 \
    "$SRC"/Tests/*.swift "$MAIN" -o "$OUT/run-tests"

DEVPULSE_NO_LOG=1 "$OUT/run-tests" "$FILTER"
