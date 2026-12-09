#!/usr/bin/env bash
# Regenerates patches/ from a working branch in a full Grayjay.Desktop clone, for when you have
# changed the code there. The patches start at the upstream commit the branch is based on: by
# default where it leaves upstream's master (or the commit upstream.ref pins); after a rebase, pass
# the new base. upstream.ref keeps a rule such as `release`; only a pinned commit moves to the base.
#
#   scripts/export-patches.sh <path-to-Grayjay.Desktop-clone> [<branch>] [<new-upstream-base>]
#
# Each commit on the branch becomes one patch. Files that only exist in this repository (the Docker
# build and its notes) are left out of the patches.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLONE="${1:?usage: scripts/export-patches.sh <Grayjay.Desktop clone> [<branch>] [<new upstream base>]}"
BRANCH="${2:-HEAD}"
REF="$(tr -d '[:space:]' < "$ROOT/upstream.ref")"
PINNED=""
if [[ "$REF" != "release" ]] && ! git -C "$CLONE" rev-parse --verify --quiet "refs/remotes/origin/$REF" >/dev/null; then
    PINNED=1
fi
if [[ -n "${3:-}" ]]; then BASE="$3"
elif [[ -n "$PINNED" ]]; then BASE="$REF"
else BASE="$(git -C "$CLONE" merge-base "$BRANCH" origin/master)"
fi

BASE="$(git -C "$CLONE" rev-parse --verify "$BASE^{commit}")"
git -C "$CLONE" merge-base --is-ancestor "$BASE" "$BRANCH" \
    || { echo "Error: $BRANCH is not based on $BASE" >&2; exit 1; }

rm -f "$ROOT"/patches/*.patch
git -C "$CLONE" format-patch --zero-commit --no-signature -o "$ROOT/patches" "$BASE..$BRANCH" \
    -- . ':(exclude)server' ':(exclude).dockerignore'
[[ -z "$PINNED" ]] || echo "$BASE" > "$ROOT/upstream.ref"
echo "Wrote $(ls "$ROOT"/patches/*.patch | wc -l) patches against upstream $BASE."
