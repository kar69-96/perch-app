#!/bin/bash
set -euo pipefail

# =============================================================================
# build-perch.sh — build Perch from this checkout and run it the way users do:
# against the production Worker, sidecar bundled into the app, installed to
# /Applications/Perch.app, state in ~/.perch-support. No release is published.
#
# This replaces whatever is in /Applications/Perch.app (including a released
# install) with this checkout's build. The bundle id stays app.perch.notch, so
# it shares the released app's UserDefaults and ~/.perch-support state.
#
# WHY RELEASE (not Debug): a Debug build splits into a launcher stub that
# dlopen()s the real code, so macOS TCC attributes Accessibility / Screen
# Recording to the bare stub and the push-to-talk hotkeys silently die.
# WHY RE-SIGN: xcodebuild signs ad-hoc, which gives a new cdhash every build and
# makes TCC drop the grants. The stable "Perch Self Signed" identity (the same
# one releases use) keeps them across rebuilds and releases.
# WHY /Applications: macOS denies the app's child exec of files under
# ~/Downloads, where checkouts usually live, so the sidecar is bundled into the
# app instead of run from the backend checkout.
#
# One-time: ./scripts/setup-signing-identity.sh creates the signing identity.
#
# Usage:  ./scripts/build-perch.sh
#
# Env:
#   PERCH_SIDECAR_SOURCE=<dir>    sidecar source (default: the sibling backend
#                                 checkout's browser-subagent, see below). With
#                                 no sidecar found the build still runs, without
#                                 the browser agent (the public-source case).
#   PERCH_SKIP_BUILD=1            reuse an existing Release Perch.app
#   PERCH_SIGN_KEYCHAIN_PASSWORD  perchdev keychain password (default: perch)
#   PERCH_WORKFLOW_SHARE_CLIENT_SECRET
#                                 real workflow-share secret (also read from
#                                 ./.env). Without it, workflow-share uploads 401
#                                 in this build — everything else still works.
# =============================================================================

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SIGN_IDENTITY="Perch Self Signed"
KEYCHAIN="$HOME/Library/Keychains/perchdev.keychain-db"
KEYCHAIN_PW="${PERCH_SIGN_KEYCHAIN_PASSWORD:-perch}"
PROJECT="$REPO_DIR/perch/notch.xcodeproj"
SCHEME="notch"
ENTITLEMENTS="$REPO_DIR/perch/notch/notch.entitlements"
# Own DerivedData so this never shares a product with package-release.sh.
DERIVED_DATA="$REPO_DIR/perch/build/DerivedData"
SOURCE_APP="$DERIVED_DATA/Build/Products/Release/Perch.app"
STAGING_DIR="$REPO_DIR/dist/staging-local"
APP_COPY="$STAGING_DIR/Perch.app"
INSTALL_APP="/Applications/Perch.app"
BUNDLE_ID="app.perch.notch"

# The sidecar lives in the private backend repo. A checkout named perch-app-<x>
# pairs with perch-backend-<x> when that worktree exists; otherwise the primary
# perch-backend checkout next to it.
REPO_PARENT="$(dirname "$REPO_DIR")"
REPO_NAME="$(basename "$REPO_DIR")"
PAIRED_BACKEND="$REPO_PARENT/${REPO_NAME/perch-app/perch-backend}"
if [ -n "${PERCH_SIDECAR_SOURCE:-}" ]; then
    SIDECAR_SOURCE="$PERCH_SIDECAR_SOURCE"
elif [ "$PAIRED_BACKEND" != "$REPO_DIR" ] && [ -f "$PAIRED_BACKEND/browser-subagent/run.sh" ]; then
    SIDECAR_SOURCE="$PAIRED_BACKEND/browser-subagent"
else
    SIDECAR_SOURCE="$REPO_PARENT/perch-backend/browser-subagent"
fi

# ── Sanity: stable signing identity present ─────────────────────────────────
if ! security find-certificate -c "${SIGN_IDENTITY}" >/dev/null 2>&1; then
    echo "❌ Signing identity '${SIGN_IDENTITY}' not found."
    echo "   Run scripts/setup-signing-identity.sh first, or TCC grants will reset."
    exit 1
fi
security unlock-keychain -p "${KEYCHAIN_PW}" "${KEYCHAIN}" 2>/dev/null || true

# ── 1. Release build ─────────────────────────────────────────────────────────
if [ "${PERCH_SKIP_BUILD:-0}" = "1" ] && [ -d "${SOURCE_APP}" ]; then
    echo "▶︎ PERCH_SKIP_BUILD=1 — reusing ${SOURCE_APP}"
else
    echo "▶︎ Building Perch (xcodebuild, Release)…"
    xcodebuild build -project "${PROJECT}" -scheme "${SCHEME}" -configuration Release \
        -derivedDataPath "${DERIVED_DATA}" \
        -destination 'platform=macOS,arch=arm64' 2>&1 | grep -E "error:|BUILD SUCCEEDED|BUILD FAILED" | tail -10
fi
if [ ! -d "${SOURCE_APP}" ]; then
    echo "❌ Release app not found at ${SOURCE_APP}"
    exit 1
fi

echo "▶︎ Quitting any running Perch…"
osascript -e 'quit app "Perch"' 2>/dev/null || true
sleep 1

# ── 2. Stage a copy (the built product is left untouched) ────────────────────
rm -rf "${STAGING_DIR}"
mkdir -p "${STAGING_DIR}"
cp -R "${SOURCE_APP}" "${APP_COPY}"
PLIST="${APP_COPY}/Contents/Info.plist"

# ── 3. Backend: the committed production Worker ──────────────────────────────
# The committed Info.plist points at prod; this script never rewrites it.
echo "   worker:   $(/usr/libexec/PlistBuddy -c 'Print :WorkerBaseURL' "${PLIST}")"

# ── 4. Inject the workflow-share client secret (optional, from env / .env) ────
if [ -z "${PERCH_WORKFLOW_SHARE_CLIENT_SECRET:-}" ] && [ -f "${REPO_DIR}/.env" ]; then
    PERCH_WORKFLOW_SHARE_CLIENT_SECRET="$(grep -m1 '^PERCH_WORKFLOW_SHARE_CLIENT_SECRET=' \
        "${REPO_DIR}/.env" | cut -d= -f2-)"
fi
if [ -n "${PERCH_WORKFLOW_SHARE_CLIENT_SECRET:-}" ]; then
    echo "▶︎ Injecting workflow-share client secret…"
    plutil -replace WorkflowShareClientSecret -string "${PERCH_WORKFLOW_SHARE_CLIENT_SECRET}" "${PLIST}"
else
    echo "⚠️  PERCH_WORKFLOW_SHARE_CLIENT_SECRET not set (env or .env) — workflow-share"
    echo "   uploads will 401 in this build. Everything else works."
fi

# ── 5. Bundle the sidecar (same seam the release uses) ───────────────────────
# Its venv + Chromium are provisioned at first agent use into ~/.perch-support,
# never the signed bundle.
if [ -f "${SIDECAR_SOURCE}/run.sh" ]; then
    echo "▶︎ Bundling sidecar from ${SIDECAR_SOURCE} → Contents/Resources/browser-subagent…"
    DEST_SIDECAR="${APP_COPY}/Contents/Resources/browser-subagent"
    mkdir -p "${DEST_SIDECAR}"
    rsync -a --delete \
        --exclude '.venv/' --exclude '__pycache__/' --exclude '*.pyc' \
        --exclude 'ms-playwright/' --exclude '.env' --exclude 'agent-profile/' \
        --exclude '.pytest_cache/' --exclude '.ruff_cache/' --exclude 'tests/' \
        --exclude '*.egg-info/' --exclude 'eval/' --exclude 'routing_eval/' \
        "${SIDECAR_SOURCE}/" "${DEST_SIDECAR}/"
else
    echo "⚠️  No sidecar at ${SIDECAR_SOURCE} — building WITHOUT the browser agent."
    echo "   Set PERCH_SIDECAR_SOURCE to a browser-subagent checkout to include it."
fi

# ── 6. Re-sign with the stable identity (keeps TCC grants across rebuilds) ────
echo "▶︎ Re-signing with the stable identity…"
codesign --force --deep --sign "${SIGN_IDENTITY}" --keychain "${KEYCHAIN}" \
    --entitlements "${ENTITLEMENTS}" --timestamp=none "${APP_COPY}"
codesign --verify --deep --strict "${APP_COPY}" && echo "   signature verifies"

# ── 7. Install to /Applications and launch from there ────────────────────────
echo "▶︎ Installing to ${INSTALL_APP}…"
rm -rf "${INSTALL_APP}"
cp -R "${APP_COPY}" "${INSTALL_APP}"
rm -rf "${STAGING_DIR}"

# PerchFreshInstallDetector treats a freshly written bundle as a fresh download
# and wipes UserDefaults + install-identity.json — right for a real download,
# wrong for a local rebuild (it would orphan the install id and its Composio
# connections every build). Set the one-shot marker Sparkle sets before an
# in-place update so the next launch keeps onboarding, sign-in and identity.
INSTALL_STATE_PLIST="$HOME/Library/Preferences/${BUNDLE_ID}.install-state.plist"
/usr/libexec/PlistBuddy -c "Add :pendingUpdateRelaunch bool true" "${INSTALL_STATE_PLIST}" 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Set :pendingUpdateRelaunch true" "${INSTALL_STATE_PLIST}"

echo "▶︎ Launching Perch…"
open "${INSTALL_APP}"
sleep 2
if pgrep -f "Perch.app/Contents/MacOS/Perch" >/dev/null; then
    echo "✅ Perch running (Release, stable-signed, ${BUNDLE_ID}, production Worker)."
else
    echo "⚠️  Perch did not appear to launch — check the notch."
fi
