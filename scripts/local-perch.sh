# local-perch.sh — sourced by scripts/build-perch.sh and .devx/{start,restore}.
#
# What a local build of Perch shares with them: where it is installed, how to
# stop it, where the user's normal Perch is kept while a local build replaces
# it, and the live sidecar folder that `devx start` syncs agent edits into.

INSTALL_APP="/Applications/Perch.app"
BUNDLE_ID="app.perch.notch"
# Info.plist key stamped on every local build (value: the checkout it came from).
# A Perch without it is the user's normal install, so it is the one to keep.
LOCAL_BUILD_INFO_KEY="PerchLocalBuildSource"
DEVX_STATE_DIR="$HOME/.perch-support/devx"
SAVED_NORMAL_APP="$DEVX_STATE_DIR/Perch-normal.app"
# The live sidecar lives outside ~/Downloads (macOS denies the app's child exec
# there) and outside the signed bundle, so it can change without re-signing.
# Its .venv stays in place beside the source (BrowserSubagentProcessSupervisor).
LIVE_SIDECAR_DIR="$DEVX_STATE_DIR/sidecar"
# Preview builds (devx start, and the warm-up build devx create starts) stay
# Release (see build-perch.sh, WHY RELEASE) but skip whole-module optimization:
# a one-file edit rebuilds in ~10s instead of ~60s. -Onone alone would switch
# Xcode to the Debug launcher-stub layout, so ENABLE_DEBUG_DYLIB=NO keeps one
# real executable. Both builds must use the same settings to share a build.
PREVIEW_BUILD_SETTINGS=(SWIFT_COMPILATION_MODE=singlefile SWIFT_OPTIMIZATION_LEVEL=-Onone
                        ENABLE_DEBUG_DYLIB=NO ENABLE_PREVIEWS=NO)
SIDECAR_RSYNC_EXCLUDES=(
    --exclude '.venv/' --exclude '__pycache__/' --exclude '*.pyc'
    --exclude 'ms-playwright/' --exclude '.env' --exclude 'agent-profile/'
    --exclude '.pytest_cache/' --exclude '.ruff_cache/' --exclude 'tests/'
    --exclude '*.egg-info/' --exclude 'eval/' --exclude 'routing_eval/'
)

# The sidecar source for an app checkout: PERCH_SIDECAR_SOURCE, else the paired
# perch-backend-<x> worktree for perch-app-<x>, else the primary perch-backend.
resolve_sidecar_source() {
    local app_repo="$1" parent name paired
    if [ -n "${PERCH_SIDECAR_SOURCE:-}" ]; then
        echo "$PERCH_SIDECAR_SOURCE"; return
    fi
    parent="$(dirname "$app_repo")"
    name="$(basename "$app_repo")"
    paired="$parent/${name/perch-app/perch-backend}"
    if [ "$paired" != "$app_repo" ] && [ -f "$paired/browser-subagent/run.sh" ]; then
        echo "$paired/browser-subagent"
    else
        echo "$parent/perch-backend/browser-subagent"
    fi
}

is_local_build() {
    /usr/libexec/PlistBuddy -c "Print :$LOCAL_BUILD_INFO_KEY" "$1/Contents/Info.plist" >/dev/null 2>&1
}

perch_is_running() {
    pgrep -f "$INSTALL_APP/Contents/MacOS/Perch" >/dev/null
}

# Only one Perch at a time: ask it to quit, then force it after 5 seconds.
# Its sidecar goes with it, bundled or live.
quit_perch() {
    osascript -e 'quit app "Perch"' >/dev/null 2>&1 || true
    local waited_seconds=0
    while perch_is_running && [ "$waited_seconds" -lt 5 ]; do
        sleep 1
        waited_seconds=$((waited_seconds + 1))
    done
    if perch_is_running; then
        echo "▶︎ Perch didn't quit; stopping it."
        pkill -9 -f "$INSTALL_APP/Contents/MacOS/Perch" || true
    fi
    stop_sidecar
}

stop_sidecar() {
    pkill -f "$LIVE_SIDECAR_DIR/" 2>/dev/null || true
    pkill -f "$INSTALL_APP/Contents/Resources/browser-subagent/" 2>/dev/null || true
}

# Before the first local build replaces the user's normal Perch, keep it for
# `devx restore`. Once one is kept it is never replaced: until restore, the
# installed app is a local build, so there is no newer normal install to keep.
save_normal_perch() {
    if [ ! -d "$SAVED_NORMAL_APP" ] && [ -d "$INSTALL_APP" ] && ! is_local_build "$INSTALL_APP"; then
        mkdir -p "$DEVX_STATE_DIR"
        mv "$INSTALL_APP" "$SAVED_NORMAL_APP"
        echo "▶︎ Saved your normal Perch (devx restore puts it back)."
    fi
}

# PerchFreshInstallDetector treats a freshly written bundle as a fresh download
# and wipes UserDefaults + install-identity.json. Set the one-shot marker Sparkle
# sets before an in-place update so the next launch keeps sign-in and identity.
mark_in_place_update() {
    local install_state_plist="$HOME/Library/Preferences/${BUNDLE_ID}.install-state.plist"
    /usr/libexec/PlistBuddy -c "Add :pendingUpdateRelaunch bool true" "$install_state_plist" 2>/dev/null \
        || /usr/libexec/PlistBuddy -c "Set :pendingUpdateRelaunch true" "$install_state_plist"
}

# Copy the sidecar source into the live folder. The venv survives a sync unless
# pyproject.toml (the dependency list) changed, in which case run.sh rebuilds it.
sync_live_sidecar() {
    local sidecar_source="$1"
    mkdir -p "$LIVE_SIDECAR_DIR"
    if ! cmp -s "$sidecar_source/pyproject.toml" "$LIVE_SIDECAR_DIR/pyproject.toml"; then
        rm -rf "$LIVE_SIDECAR_DIR/.venv"
    fi
    rsync -a --delete "${SIDECAR_RSYNC_EXCLUDES[@]}" "$sidecar_source/" "$LIVE_SIDECAR_DIR/"
}

# The warm-up build `devx create` starts in the background (.devx/setup).
warm_build_pid_file() { echo "$1/perch/build/warm-build.pid"; }

# Wait for a warm-up build in this checkout to finish: two builds can't share
# one DerivedData at once.
wait_for_warm_build() {
    local pid_file pid
    pid_file="$(warm_build_pid_file "$1")"
    [ -f "$pid_file" ] || return 0
    pid="$(cat "$pid_file")"
    if kill -0 "$pid" 2>/dev/null; then
        echo "▶︎ Waiting for the warm-up build to finish ($1/perch/build/warm-build.log)…"
        while kill -0 "$pid" 2>/dev/null; do sleep 2; done
    fi
    rm -f "$pid_file"
}

# Keep one Perch build on disk. After a checkout builds, the other perch-app
# checkouts' DerivedData (about 1.5 GB each) is deleted; the one left is what
# devx create clones to warm a new worktree. A checkout with a build running
# right now (another session, or a warm-up) is left alone. Release builds keep
# their own DerivedData-release.
prune_other_builds() {
    local this_repo="$1" derived_data other_repo removed_count=0
    for derived_data in "$(dirname "$this_repo")"/perch-app*/perch/build/DerivedData; do
        [ -d "$derived_data" ] || continue
        other_repo="${derived_data%/perch/build/DerivedData}"
        [ "$other_repo" = "$this_repo" ] && continue
        pgrep -f "$other_repo/perch/" >/dev/null && continue
        rm -rf "$derived_data"
        removed_count=$((removed_count + 1))
    done
    if [ "$removed_count" -gt 0 ]; then
        echo "▶︎ Removed $removed_count other Perch build(s); only this one stays on disk."
    fi
}
