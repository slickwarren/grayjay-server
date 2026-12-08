#!/usr/bin/env bash
# Regenerates patches/ from a working branch in a full Grayjay.Desktop clone, for when you have
# changed the code there. The branch must be based on the upstream commit in upstream.ref (or pass
# the new base after a rebase, which is then written to upstream.ref).
#
#   scripts/export-patches.sh <path-to-Grayjay.Desktop-clone> [<branch>] [<new-upstream-base>]
#
# Each commit on the branch becomes one patch. Files that only exist in this repository (the Docker
# build and its notes) are left out of the patches.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLONE="${1:?usage: scripts/export-patches.sh <Grayjay.Desktop clone> [<branch>] [<new upstream base>]}"
BRANCH="${2:-HEAD}"
BASE="${3:-$(tr -d '[:space:]' < "$ROOT/upstream.ref")}"

BASE="$(git -C "$CLONE" rev-parse --verify "$BASE^{commit}")"
git -C "$CLONE" merge-base --is-ancestor "$BASE" "$BRANCH" \
    || { echo "Error: $BRANCH is not based on $BASE" >&2; exit 1; }

rm -f "$ROOT"/patches/*.patch
git -C "$CLONE" format-patch --zero-commit --no-signature -o "$ROOT/patches" "$BASE..$BRANCH" \
    -- . ':(exclude)server' ':(exclude).dockerignore'
echo "$BASE" > "$ROOT/upstream.ref"
echo "Wrote $(ls "$ROOT"/patches/*.patch | wc -l) patches against upstream $BASE."
