#!/usr/bin/env bash
# Builds Grayjay Desktop from FUTO's upstream source with the patches in patches/ applied, as a
# headless server image, and runs it on a server (over ssh) or on this machine.
#
#   ./deploy.sh              build, then deploy
#   ./deploy.sh build        only build the image
#   ./deploy.sh deploy       only deploy the image the last build made
#
# Options:
#   --upstream <ref>         upstream commit, tag or branch to build (default: the one in upstream.ref)
#
# Settings come from the environment or from deploy.env next to this script (see deploy.env.example).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ -f "$ROOT/deploy.env" ]] && source "$ROOT/deploy.env"

UPSTREAM_URL="${UPSTREAM_URL:-https://gitlab.futo.org/videostreaming/Grayjay.Desktop.git}"
UPSTREAM_REF="${UPSTREAM_REF:-$(tr -d '[:space:]' < "$ROOT/upstream.ref")}"
BUILD_DIR="${BUILD_DIR:-$ROOT/.build/Grayjay.Desktop}"
IMAGE_NAME="${IMAGE_NAME:-grayjay-server}"
DEPLOY_HOST="${DEPLOY_HOST:-}"           # ssh destination such as user@host; empty means this machine
CONTAINER_NAME="${CONTAINER_NAME:-grayjay}"
DATA_VOLUME="${DATA_VOLUME:-grayjay-data}"

step="all"
while [[ $# -gt 0 ]]; do
    case "$1" in
        build|deploy|all) step="$1" ;;
        --upstream) UPSTREAM_REF="${2:?--upstream needs a ref}"; shift ;;
        -h|--help) sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "Unknown argument: $1 (try --help)" >&2; exit 2 ;;
    esac
    shift
done

log() { printf '\n==> %s\n' "$*"; }
die() { printf '\nError: %s\n' "$*" >&2; exit 1; }

# The image tag names both inputs: the upstream commit and the patch set.
image_tag() {
    local upstream patches
    upstream="$(git -C "$BUILD_DIR" rev-parse --short=10 HEAD~"$(ls "$ROOT"/patches/*.patch | wc -l)")"
    patches="$(cat "$ROOT"/patches/*.patch "$ROOT"/docker/* | sha256sum | cut -c1-8)"
    echo "$IMAGE_NAME:$upstream-$patches"
}

build() {
    command -v docker >/dev/null || die "docker is not installed"

    # LFS files (native libraries for every platform) are skipped here; the Docker build fetches
    # only the Linux ones it needs.
    export GIT_LFS_SKIP_SMUDGE=1

    if [[ ! -d "$BUILD_DIR/.git" ]]; then
        log "Cloning upstream $UPSTREAM_URL"
        mkdir -p "$(dirname "$BUILD_DIR")"
        git clone "$UPSTREAM_URL" "$BUILD_DIR"
    else
        log "Fetching upstream"
        git -C "$BUILD_DIR" remote set-url origin "$UPSTREAM_URL"
        git -C "$BUILD_DIR" fetch --tags origin
    fi

    # Always start from a clean upstream tree: anything left from the last build is discarded.
    git -C "$BUILD_DIR" am --abort >/dev/null 2>&1 || true
    local commit
    commit="$(git -C "$BUILD_DIR" rev-parse --verify --quiet "origin/$UPSTREAM_REF^{commit}" \
        || git -C "$BUILD_DIR" rev-parse --verify "$UPSTREAM_REF^{commit}")" \
        || die "upstream ref '$UPSTREAM_REF' not found"
    log "Checking out upstream $UPSTREAM_REF ($commit)"
    git -C "$BUILD_DIR" checkout --quiet --force --detach "$commit"
    git -C "$BUILD_DIR" clean -fdxq
    git -C "$BUILD_DIR" submodule sync --quiet --recursive
    git -C "$BUILD_DIR" submodule update --init --recursive --force

    log "Applying $(ls "$ROOT"/patches/*.patch | wc -l) patches"
    if ! git -C "$BUILD_DIR" -c user.name="grayjay-server deploy.sh" -c user.email="deploy@localhost" \
            am --3way --quiet "$ROOT"/patches/*.patch; then
        git -C "$BUILD_DIR" am --show-current-patch=diff >/dev/null 2>&1 || true
        die "a patch does not apply to upstream $UPSTREAM_REF. The checkout in $BUILD_DIR is left
mid-apply so you can look (git -C $BUILD_DIR am --abort to give up). Build from the pinned commit
in upstream.ref, or rebase the patches (see README: Updating to a newer upstream)."
    fi
    git -C "$BUILD_DIR" --no-pager log --oneline -n "$(ls "$ROOT"/patches/*.patch | wc -l)"

    cp "$ROOT/docker/dockerignore" "$BUILD_DIR/.dockerignore"
    local tag
    tag="$(image_tag)"
    log "Building $tag"
    DOCKER_BUILDKIT=1 docker build -f "$ROOT/docker/Dockerfile" -t "$tag" -t "$IMAGE_NAME:latest" "$BUILD_DIR"
    mkdir -p "$ROOT/.build"
    echo "$tag" > "$ROOT/.build/last-image"
    log "Built $tag"
}

# Runs a shell command on the deploy target: over ssh, or here when DEPLOY_HOST is empty.
on_target() {
    if [[ -n "$DEPLOY_HOST" ]]; then ssh -o BatchMode=yes "$DEPLOY_HOST" "$1"; else bash -c "$1"; fi
}

deploy() {
    [[ -f "$ROOT/.build/last-image" ]] || die "nothing built yet: run ./deploy.sh build first"
    local tag
    tag="$(cat "$ROOT/.build/last-image")"
    docker image inspect "$tag" >/dev/null 2>&1 || die "image $tag is gone: run ./deploy.sh build again"

    if [[ -n "$DEPLOY_HOST" ]]; then
        log "Copying $tag to $DEPLOY_HOST"
        docker save "$tag" | gzip -1 | ssh -o BatchMode=yes "$DEPLOY_HOST" 'gunzip | docker load'
    fi

    # --network host: the TV must reach the media proxy on 11339, and casting discovery needs it.
    # The Watchtower label stops Watchtower from pulling an unrelated image of the same name.
    log "Replacing container $CONTAINER_NAME on ${DEPLOY_HOST:-this machine} (data volume $DATA_VOLUME is kept)"
    on_target "docker stop -t 15 $(printf %q "$CONTAINER_NAME") >/dev/null 2>&1
        docker rm $(printf %q "$CONTAINER_NAME") >/dev/null 2>&1
        docker run -d --name $(printf %q "$CONTAINER_NAME") --restart unless-stopped --network host \
            -v $(printf %q "$DATA_VOLUME"):/data \
            --label com.centurylinklabs.watchtower.enable=false \
            $(printf %q "$tag") >/dev/null"

    log "Waiting for the server to answer"
    local code=""
    if ! on_target "command -v curl" >/dev/null; then
        echo "curl is not installed on the target, so the check is skipped. See: docker logs $CONTAINER_NAME"
        code="skipped"
    fi
    for _ in $(seq 1 30); do
        [[ "$code" == "skipped" ]] && break
        code="$(on_target "curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:11338/web/" || true)"
        [[ "$code" == "401" || "$code" == "200" ]] && break
        sleep 2
    done
    case "$code" in
        401) echo "Up: unpaired requests get 401, as they should." ;;
        skipped) ;;
        200) echo "Up, but it answered 200 without pairing: is --ignore-security set?" ;;
        *) die "no answer from the server (last status '$code'). Check: docker logs $CONTAINER_NAME" ;;
    esac
    cat <<EOF

Deployed $tag.
The pairing token is in the data volume (it is created on first start and kept across deploys):
  ${DEPLOY_HOST:+ssh $DEPLOY_HOST }docker exec $CONTAINER_NAME cat /data/Grayjay/server_token
Reopen the TV app to load the new UI. Older images stay on the target for rollback:
  ${DEPLOY_HOST:+ssh $DEPLOY_HOST }docker images $IMAGE_NAME
EOF
}

case "$step" in
    build) build ;;
    deploy) deploy ;;
    all) build; deploy ;;
esac
