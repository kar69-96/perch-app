#!/usr/bin/env bash
#
# check-build-warnings.sh <xcodebuild-log> — the app's lint.
#
# Fails when the build reports more distinct compiler warnings in the app's own
# sources than scripts/build-warning-limit.txt allows. The limit is today's
# count (mostly Swift 6 concurrency warnings), so it can only go down: lower it
# in the same PR that fixes warnings. Warnings from Swift packages don't count.
#
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
log="${1:?usage: check-build-warnings.sh <xcodebuild-log>}"
# Fail closed: no build log means nothing was measured.
grep -q 'BUILD SUCCEEDED' "$log" || { echo "error: $log is not a finished build log" >&2; exit 1; }
warning_limit="$(tr -d '[:space:]' < "$REPO_ROOT/scripts/build-warning-limit.txt")"

app_warnings="$(grep -E ': warning: ' "$log" | grep -v '/SourcePackages/' | sort -u || true)"
warning_count="$(printf '%s' "$app_warnings" | grep -c . || true)"

echo "compiler warnings in app sources: $warning_count (limit $warning_limit)"
if [ "$warning_count" -gt "$warning_limit" ]; then
  printf '%s\n' "$app_warnings"
  echo "error: the build added compiler warnings; fix the new ones above." >&2
  exit 1
fi
if [ "$warning_count" -lt "$warning_limit" ]; then
  echo "note: fewer warnings than the limit; lower scripts/build-warning-limit.txt to $warning_count."
fi
