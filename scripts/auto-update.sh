#!/usr/bin/env bash
# The unattended update, run on the server early each morning by grayjay-update.timer (see
# README: Automatic updates). When upstream (what upstream.ref names: normally its newest release)
# with the patches is not what the container runs, it builds that and deploys it, unless someone
# is using Grayjay. A run that has to wait leaves the update to the next run.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEPLOY="$ROOT/deploy.sh"
[[ -f "$ROOT/deploy.env" ]] && source "$ROOT/deploy.env"
CONTAINER_NAME="${CONTAINER_NAME:-grayjay}"
BUILD_DIR="${BUILD_DIR:-$ROOT/.build/Grayjay.Desktop}"

log() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }

mkdir -p "$ROOT/.build"
exec 9>"$ROOT/.build/update.lock"
flock -n 9 || { log "Skipping: another update or deploy is running."; exit 0; }
export GRAYJAY_LOCK_HELD=1

main() {
    local tag running
    tag="$("$DEPLOY" tag)" || { log "ERROR: could not work out what to build (see above)."; exit 1; }
    running="$(docker inspect -f '{{.Config.Image}}' "$CONTAINER_NAME" 2>/dev/null || true)"
    if [[ "$tag" == "$running" ]]; then
        log "Nothing new: $tag is running."
        return
    fi

    # A newer upstream deployed by hand (deploy.sh --upstream master, say) stays until the
    # tracked upstream catches up with it.
    local want="${tag##*:}" have="${running##*:}"
    want="${want%-*}"
    have="${have%-*}"
    if [[ "$have" =~ ^[0-9a-f]{10}$ && "$have" != "$want" ]] \
            && git -C "$BUILD_DIR" merge-base --is-ancestor "$want" "$have" 2>/dev/null; then
        log "Nothing new: $running is built from a newer upstream than $tag would be."
        return
    fi

    local reason
    if reason="$("$DEPLOY" in-use)"; then
        log "Deferred: ${reason#In use: }. The next run tries again."
        return
    fi

    log "Updating ${running:-(no container)} to $tag"
    "$DEPLOY" build || { log "ERROR: the build failed; ${running:-nothing} keeps running."; exit 1; }
    local rc=0
    "$DEPLOY" deploy || rc=$?
    case "$rc" in
        0) log "Done: $tag is running." ;;
        75) log "Deferred: Grayjay came into use during the build. $tag is built, and the next run deploys it." ;;
        *) log "ERROR: the deploy failed (exit $rc); see above."; exit 1 ;;
    esac
}

main "$@"
