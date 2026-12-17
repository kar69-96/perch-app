#!/usr/bin/env bash
#
# run-swift-tests.sh — runs the app's pure-logic tests.
#
# The Xcode project has no test target, and adding one would drag XCTest and a
# whole app-hosted bundle into what is really a handful of pure functions. So
# the logic worth testing is kept free of AppKit/Combine/Defaults, and compiled
# straight from source here with swiftc.
#
# Sources under test must import nothing but Foundation. Anything that needs the
# app's frameworks belongs in the thin layer around them, not in these files.
#
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

# Sources under test — pure Swift, Foundation only.
# Empty is valid: the harness stays in place so a new suite is one line away.
SOURCES=(
  "perch/notch/PerchBackend/Workflows/Agent/WorkflowAgentModels.swift"
  # Scheduled projects. The reconciler decides what recurs on the user's machine and the
  # store's decoder decides whether their existing schedules survive an upgrade, so both
  # are worth real tests. All Foundation-only; WorkflowScheduler itself is not (it is
  # @MainActor over WorkflowRunCoordinator), which is exactly why the logic worth testing
  # lives out here in the first place.
  "perch/notch/Dashboard/PerchSupportPaths.swift"
  "perch/notch/PerchBackend/Workflows/Schedule/WorkflowScheduleModels.swift"
  "perch/notch/PerchBackend/Workflows/Schedule/WorkflowScheduleStore.swift"
  "perch/notch/PerchBackend/Workflows/Schedule/ProjectScheduleReconciler.swift"
)

for source in ${SOURCES[@]+"${SOURCES[@]}"}; do
  if [[ ! -f "$source" ]]; then
    echo "❌ missing source under test: $source" >&2
    exit 1
  fi
done

BUILD_DIR="$(mktemp -d)"
trap 'rm -rf "$BUILD_DIR"' EXIT

echo "🔨 compiling pure-logic tests…"
swiftc -O -warnings-as-errors \
  -o "$BUILD_DIR/run-tests" \
  ${SOURCES[@]+"${SOURCES[@]}"} \
  Tests/*.swift

echo "🧪 running…"
"$BUILD_DIR/run-tests"
