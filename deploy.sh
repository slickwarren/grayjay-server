#!/usr/bin/env bash
# Builds Grayjay Desktop from FUTO's upstream source with the patches in patches/ applied, as a
# headless server image, and runs it on a server (over ssh) or on this machine.
#
#   ./deploy.sh                   build, then deploy
#   ./deploy.sh build             only build the image (skipped when that exact image already exists)
#   ./deploy.sh deploy            only deploy the image the last build made
#   ./deploy.sh tag               print the tag a build would give the image now, and build nothing
#   ./deploy.sh in-use            say whether someone is using Grayjay on the server right now
#   ./deploy.sh install-updater   set up the daily automatic update on the server (README: Automatic updates)
#
# Options:
#   --upstream <ref>   upstream to build: release (its newest release tag), master, or a commit or
#                      tag to pin (default: what upstream.ref says)
#   --image <tag>      deploy this image instead of the last build's
#   --now              deploy even while Grayjay is in use (on screen on the TV, or playing a video)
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
REMOTE_DIR="${REMOTE_DIR:-grayjay-server}"   # copy of this directory on DEPLOY_HOST, from the ssh user's home
CONTAINER_NAME="${CONTAINER_NAME:-grayjay}"
DATA_VOLUME="${DATA_VOLUME:-grayjay-data}"
BUILD_MEMORY="${BUILD_MEMORY:-}"         # memory cap for the build, such as 4g; empty means no cap
TV_HOST="${TV_HOST:-}"                   # the TV's address, to hold back a deploy while Grayjay is on screen
TV_APP_ID="${TV_APP_ID:-Pq4pztytHO.Grayjay}"
TRAILER_CLIENTS="${TRAILER_CLIENTS:-}"   # devices that may play trailers without pairing (README: Trailers for another app)
KEEP_IMAGES="${KEEP_IMAGES:-3}"
KEEP_BACKUPS="${KEEP_BACKUPS:-5}"
BACKUP_DIR="${BACKUP_DIR:-$ROOT/backups}"

# Exit status of a deploy held back because Grayjay is in use (EX_TEMPFAIL).
readonly IN_USE=75

step="all"
DEPLOY_IMAGE=""
DEPLOY_NOW=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        build|deploy|all|tag|in-use|install-updater) step="$1" ;;
        --upstream) UPSTREAM_REF="${2:?--upstream needs a ref}"; shift ;;
        --image) DEPLOY_IMAGE="${2:?--image needs an image tag}"; shift ;;
        --now) DEPLOY_NOW=1 ;;
        -h|--help) sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "Unknown argument: $1 (try --help)" >&2; exit 2 ;;
    esac
    shift
done

# Progress goes to stderr, so `deploy.sh tag` prints nothing but the tag on stdout.
log() { printf '\n==> %s\n' "$*" >&2; }
die() { printf '\nError: %s\n' "$*" >&2; exit 1; }

ssh_host() { ssh -o BatchMode=yes "$DEPLOY_HOST" "$1"; }

# ---------------------------------------------------------------------------------------------
# Upstream and the image tag

fetch_upstream() {
    # LFS files (native libraries for every platform) are skipped here; the Docker build fetches
    # only the Linux ones it needs.
    export GIT_LFS_SKIP_SMUDGE=1
    if [[ ! -d "$BUILD_DIR/.git" ]]; then
        log "Cloning upstream $UPSTREAM_URL"
        mkdir -p "$(dirname "$BUILD_DIR")"
        git clone --quiet "$UPSTREAM_URL" "$BUILD_DIR" >&2
    else
        git -C "$BUILD_DIR" remote set-url origin "$UPSTREAM_URL"
        git -C "$BUILD_DIR" fetch --quiet --prune --tags --force origin >&2
    fi
}

# Sets UPSTREAM_COMMIT, and UPSTREAM_NAME to what it was found as (for `release`, the tag).
resolve_upstream() {
    local ref="$UPSTREAM_REF"
    if [[ "$ref" == "release" ]]; then
        # Upstream tags its releases with plain numbers: 1, 2, ... 25.
        ref="$(git -C "$BUILD_DIR" tag -l | grep -E '^[0-9]+$' | sort -n | tail -1 || true)"
        [[ -n "$ref" ]] || die "upstream has no release tags (numbered tags such as 25)"
    fi
    UPSTREAM_COMMIT="$(git -C "$BUILD_DIR" rev-parse --verify --quiet "refs/remotes/origin/$ref^{commit}" \
        || git -C "$BUILD_DIR" rev-parse --verify --quiet "refs/tags/$ref^{commit}" \
        || git -C "$BUILD_DIR" rev-parse --verify --quiet "$ref^{commit}")" \
        || die "upstream ref '$ref' not found"
    UPSTREAM_NAME="$ref"
}

patch_count() { ls "$ROOT"/patches/*.patch | wc -l; }
patch_hash() { cat "$ROOT"/patches/*.patch "$ROOT"/docker/* | sha256sum | cut -c1-8; }

# The image tag names both inputs: the upstream commit and the patch set.
image_tag() { echo "$IMAGE_NAME:${UPSTREAM_COMMIT:0:10}-$(patch_hash)"; }

# ---------------------------------------------------------------------------------------------
# build

build() {
    command -v docker >/dev/null || die "docker is not installed"
    fetch_upstream
    resolve_upstream
    local tag
    tag="$(image_tag)"
    mkdir -p "$ROOT/.build"
    if docker image inspect "$tag" >/dev/null 2>&1; then
        log "$tag is already built (upstream $UPSTREAM_NAME with these patches)"
        echo "$tag" > "$ROOT/.build/last-image"
        return
    fi

    # Always start from a clean upstream tree: anything left from the last build is discarded.
    git -C "$BUILD_DIR" am --abort >/dev/null 2>&1 || true
    log "Checking out upstream $UPSTREAM_NAME ($UPSTREAM_COMMIT)"
    git -C "$BUILD_DIR" checkout --quiet --force --detach "$UPSTREAM_COMMIT"
    git -C "$BUILD_DIR" clean -fdxq
    git -C "$BUILD_DIR" submodule sync --quiet --recursive
    git -C "$BUILD_DIR" submodule update --init --recursive --force >&2

    log "Applying $(patch_count) patches"
    if ! git -C "$BUILD_DIR" -c user.name="grayjay-server deploy.sh" -c user.email="deploy@localhost" \
            am --3way --quiet "$ROOT"/patches/*.patch >&2; then
        die "a patch does not apply to upstream $UPSTREAM_NAME ($UPSTREAM_COMMIT). The checkout in
$BUILD_DIR is left mid-apply so you can look (git -C $BUILD_DIR am --abort to give up). Build a
release the patches fit (--upstream <tag>, or pin it in upstream.ref), or rebase the patches (see
README: Changing the patches)."
    fi
    git -C "$BUILD_DIR" --no-pager log --oneline -n "$(patch_count)" >&2

    cp "$ROOT/docker/dockerignore" "$BUILD_DIR/.dockerignore"
    log "Building $tag"
    if [[ -n "$BUILD_MEMORY" ]]; then
        build_capped "$tag"
    else
        DOCKER_BUILDKIT=1 docker build -f "$ROOT/docker/Dockerfile" -t "$tag" -t "$IMAGE_NAME:latest" "$BUILD_DIR" >&2
    fi
    echo "$tag" > "$ROOT/.build/last-image"
    log "Built $tag"
}

# `docker build` runs inside dockerd, out of reach of whatever limits the caller has (a systemd
# unit's MemoryMax, nice). A BuildKit container of its own can be capped, and keeps its build cache
# apart from everything else on the machine. The build's own memory peaks at about 1.4 GB; the
# rest of the cap is page cache, which the kernel reclaims under the cap.
build_capped() {
    local tag="$1" builder="$IMAGE_NAME-builder" want have
    want="$(numfmt --from=iec "${BUILD_MEMORY^^}")"
    have="$(docker inspect -f '{{.HostConfig.Memory}}' "buildx_buildkit_${builder}0" 2>/dev/null || true)"
    if [[ -n "$have" && "$have" != "$want" ]]; then
        log "Recreating builder $builder for the new memory cap"
        docker buildx rm "$builder" >/dev/null 2>&1 || true
    fi
    if ! docker buildx inspect "$builder" >/dev/null 2>&1; then
        log "Creating builder $builder (memory capped at $BUILD_MEMORY, low CPU priority)"
        docker buildx create --name "$builder" --driver docker-container \
            --driver-opt "memory=$BUILD_MEMORY" --driver-opt "memory-swap=$BUILD_MEMORY" \
            --driver-opt cpu-shares=128 >/dev/null
    fi
    local rc=0
    docker buildx build --builder "$builder" --load --progress=plain \
        -f "$ROOT/docker/Dockerfile" -t "$tag" -t "$IMAGE_NAME:latest" "$BUILD_DIR" >&2 || rc=$?
    # Keep the cache for the next build, within bounds, and free the builder's memory until then.
    docker buildx prune --builder "$builder" --force --max-used-space 8gb >/dev/null 2>&1 \
        || log "Note: could not trim the build cache of $builder"
    docker buildx stop "$builder" >/dev/null 2>&1 || true
    (( rc == 0 )) || die "the build failed (see above)"
}

# ---------------------------------------------------------------------------------------------
# Is someone using Grayjay? (runs on the machine with the container)

# Prints why Grayjay counts as in use, and succeeds, when someone may be watching: the TV has
# Grayjay on screen, or the media proxy sent video in the last minute. A TV that is off, or in
# standby, does not count, even with Grayjay open in the background.
in_use() {
    if [[ -n "$TV_HOST" ]]; then
        local power app
        power="$(curl -s --max-time 4 "http://$TV_HOST:8001/api/v2/" | grep -oP '"PowerState"\s*:\s*"\K[^"]+' || true)"
        if [[ "$power" == "on" ]]; then
            app="$(curl -s --max-time 4 "http://$TV_HOST:8001/api/v2/applications/$TV_APP_ID" || true)"
            if [[ "$app" =~ \"visible\"[[:space:]]*:[[:space:]]*true ]]; then
                echo "Grayjay is on screen on the TV at $TV_HOST"
                return 0
            fi
        fi
    fi
    # Every media connection's info line has lastsnd:<ms since it last sent data>. Idle keep-alive
    # connections, which a paused or backgrounded player can leave open, do not count.
    local recent
    recent="$(ss -Htni state established '( sport = :11339 )' 2>/dev/null \
        | grep -oP 'lastsnd:\K[0-9]+' | awk '$1 < 60000' | wc -l || true)"
    if (( recent > 0 )); then
        echo "the media proxy sent video in the last minute ($recent connections)"
        return 0
    fi
    return 1
}

# ---------------------------------------------------------------------------------------------
# deploy

deploy() {
    local tag="$DEPLOY_IMAGE"
    if [[ -z "$tag" ]]; then
        [[ -f "$ROOT/.build/last-image" ]] || die "nothing built yet: run ./deploy.sh build first"
        tag="$(cat "$ROOT/.build/last-image")"
    fi
    if [[ -n "$DEPLOY_HOST" ]]; then deploy_remote "$tag"; else swap "$tag"; fi
}

# Copies this directory to the server, so that the server's automatic updates build the same
# patches that were deployed last. The excluded paths are each side's own state (what .gitignore
# lists); listing them here, rather than reading .gitignore, also keeps --delete off the server's
# deploy.env when its copy has no .gitignore yet.
sync_to_host() {
    command -v rsync >/dev/null || die "rsync is not installed"
    log "Copying the scripts and patches to $DEPLOY_HOST:$REMOTE_DIR"
    ssh_host "mkdir -p $(printf %q "$REMOTE_DIR")"
    rsync -a --delete --exclude=/.git --exclude=/.build/ --exclude=/deploy.env --exclude=/backups/ \
        --exclude=/update.log -e "ssh -o BatchMode=yes" "$ROOT/" "$DEPLOY_HOST:$REMOTE_DIR/"
}

deploy_remote() {
    local tag="$1"
    sync_to_host
    if ssh_host "docker image inspect $(printf %q "$tag")" >/dev/null 2>&1; then
        log "$DEPLOY_HOST already has $tag"
    else
        docker image inspect "$tag" >/dev/null 2>&1 || die "image $tag is not here: run ./deploy.sh build first"
        log "Copying $tag to $DEPLOY_HOST"
        docker save "$tag" | gzip -1 | ssh_host 'gunzip | docker load' >/dev/null
    fi
    log "Deploying on $DEPLOY_HOST"
    ssh_host "$(printf %q "$REMOTE_DIR")/deploy.sh deploy --image $(printf %q "$tag")${DEPLOY_NOW:+ --now}"
}

# Replaces the container on this machine, keeping the data volume, then checks the new one and
# rolls back to the old image (and the volume as it was) if it fails.
swap() {
    local tag="$1" reason previous="" before_license="" before_sources="" before_logins="" backup=""
    docker image inspect "$tag" >/dev/null 2>&1 || die "image $tag is not on this machine"

    # The automatic update holds this lock already; a deploy by hand waits for it.
    if [[ -z "${GRAYJAY_LOCK_HELD:-}" ]]; then
        mkdir -p "$ROOT/.build"
        exec 9>"$ROOT/.build/update.lock"
        flock -w 600 9 || die "an automatic update is still running ($ROOT/.build/update.lock)"
    fi

    if [[ -z "$DEPLOY_NOW" ]] && reason="$(in_use)"; then
        echo "Not deploying $tag now: $reason. Run it again later, or with --now." >&2
        exit $IN_USE
    fi

    previous="$(docker inspect -f '{{.Config.Image}}' "$CONTAINER_NAME" 2>/dev/null || true)"
    if [[ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER_NAME" 2>/dev/null || true)" == "true" ]]; then
        before_license="$(authed_get /Buy/DidPurchase || true)"
        before_sources="$(count_enabled_plugins || true)"
        before_logins="$(count_logged_in_plugins || true)"
        log "Running now: $previous (license: ${before_license:-unknown}, enabled plugins: ${before_sources:-unknown}, logged in: ${before_logins:-unknown})"
    fi

    if [[ -n "$previous" ]]; then
        log "Stopping $CONTAINER_NAME"
        docker stop -t 15 "$CONTAINER_NAME" >/dev/null 2>&1 || true
    fi
    if docker volume inspect "$DATA_VOLUME" >/dev/null 2>&1; then
        backup="$(backup_volume "$tag")"
    fi

    log "Starting $tag"
    start_container "$tag"
    if verify "$before_license" "$before_sources" "$before_logins"; then
        prune_images "$tag"
        prune_backups
        cat >&2 <<EOF

Deployed $tag.
The pairing token is in the data volume (it is created on first start and kept across deploys):
  docker exec $CONTAINER_NAME cat /data/Grayjay/server_token
Reopen the TV app to load the new UI. The last $KEEP_IMAGES images stay here for rollback:
  docker images $IMAGE_NAME
EOF
        return
    fi

    echo "The new container failed its checks. Its last log lines:" >&2
    docker logs --tail 50 "$CONTAINER_NAME" >&2 2>&1 || true
    [[ -n "$previous" && "$previous" != "$tag" ]] || die "$tag failed its checks, and there is no earlier image to roll back to"
    log "Rolling back to $previous"
    docker stop -t 15 "$CONTAINER_NAME" >/dev/null 2>&1 || true
    [[ -z "$backup" ]] || restore_volume "$backup" "$previous"
    start_container "$previous"
    if verify "$before_license" "$before_sources" "$before_logins"; then
        die "ROLLED BACK: $tag failed its checks, so $previous runs again${backup:+ (data restored from $backup)}."
    fi
    die "$tag failed its checks, and so did $previous after rolling back. Check: docker logs $CONTAINER_NAME"
}

# --network host: the TV must reach the media proxy on 11339, and casting discovery needs it.
# The Watchtower label stops Watchtower from pulling an unrelated image of the same name.
start_container() {
    docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
    docker run -d --name "$CONTAINER_NAME" --restart unless-stopped --network host \
        -v "$DATA_VOLUME:/data" \
        -e GRAYJAY_TRAILER_CLIENTS="$TRAILER_CLIENTS" \
        --label com.centurylinklabs.watchtower.enable=false \
        "$1" >/dev/null
}

# GETs a path from the running server as a paired client. The token is read from the volume and
# handed to curl on stdin, so it never appears in a process list or in any output.
authed_get() {
    local token
    token="$(docker exec "$CONTAINER_NAME" cat /data/Grayjay/server_token 2>/dev/null)" || return 1
    [[ -n "$token" ]] || return 1
    printf 'Cookie: grayjay_server_token=%s\n' "$token" | curl -sf --max-time 10 -H @- "http://127.0.0.1:11338$1"
}

count_enabled_plugins() {
    command -v python3 >/dev/null || return 1
    authed_get /sources/SourcesEnabled | python3 -c 'import json, sys; print(len(json.load(sys.stdin)))'
}

# Counts the enabled plugins that hold a login, such as one sent from a phone. A login is hard to
# get back (it needs the phone again), so an update that comes up without it rolls back. This sees a
# login that is gone from the store, not one whose key file was lost.
count_logged_in_plugins() {
    command -v python3 >/dev/null || return 1
    local ids id n=0
    ids="$(authed_get /sources/SourcesEnabled | python3 -c 'import json, sys; print("\n".join(p["id"] for p in json.load(sys.stdin)))')" || return 1
    for id in $ids; do
        [[ "$id" =~ ^[A-Za-z0-9_-]+$ ]] || continue
        if authed_get "/sources/SourceDetails?id=$id" \
            | python3 -c 'import json, sys; sys.exit(0 if json.load(sys.stdin).get("hasLoggedIn") else 1)'; then
            n=$((n + 1))
        fi
    done
    echo "$n"
}

# Checks the running container. Arguments: the license state, enabled plugin count and logged-in
# plugin count from before the deploy (empty to skip that check).
verify() {
    local want_license="$1" want_sources="$2" want_logins="${3:-}" code="" i
    for i in $(seq 1 30); do
        code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:11338/web/ || true)"
        [[ "$code" == "401" || "$code" == "200" ]] && break
        sleep 2
    done
    case "$code" in
        401) echo "  ok: it answers, and unpaired requests get 401" >&2 ;;
        200) echo "  FAILED: it answers without pairing (is --ignore-security set?)" >&2; return 1 ;;
        *) echo "  FAILED: no answer on port 11338 (last status '$code')" >&2; return 1 ;;
    esac

    local served built
    served="$(authed_get /web/index.html | grep -o 'assets/index-[A-Za-z0-9_-]*\.js' | head -1 || true)"
    built="$(docker exec "$CONTAINER_NAME" cat /app/wwwroot/web/index.html 2>/dev/null \
        | grep -o 'assets/index-[A-Za-z0-9_-]*\.js' | head -1 || true)"
    if [[ -z "$served" || "$served" != "$built" ]]; then
        echo "  FAILED: a paired client gets UI '${served:-nothing}', not the image's '${built:-?}'" >&2
        return 1
    fi
    echo "  ok: a paired client gets this image's UI ($served)" >&2

    if [[ -n "$want_license" ]]; then
        local license
        license="$(authed_get /Buy/DidPurchase || true)"
        [[ "$license" == "$want_license" ]] \
            || { echo "  FAILED: license state is '${license:-unknown}', was '$want_license'" >&2; return 1; }
        echo "  ok: license state unchanged ($license)" >&2
    fi

    if [[ "$want_sources" =~ ^[0-9]+$ ]]; then
        # Plugins load in the background after start.
        local n=""
        for i in $(seq 1 30); do
            n="$(count_enabled_plugins || true)"
            [[ "$n" =~ ^[0-9]+$ ]] && (( n >= want_sources )) && break
            sleep 2
        done
        [[ "$n" =~ ^[0-9]+$ ]] && (( n >= want_sources )) \
            || { echo "  FAILED: ${n:-no} enabled plugins, was $want_sources" >&2; return 1; }
        echo "  ok: $n enabled plugins, as before" >&2
    fi

    if [[ "$want_logins" =~ ^[0-9]+$ ]] && (( want_logins > 0 )); then
        local logins
        logins="$(count_logged_in_plugins || true)"
        [[ "$logins" =~ ^[0-9]+$ ]] && (( logins >= want_logins )) \
            || { echo "  FAILED: ${logins:-no} plugins logged in, was $want_logins" >&2; return 1; }
        echo "  ok: $logins plugins logged in, as before" >&2
    fi

    local state
    state="$(docker inspect -f '{{.State.Running}} {{.RestartCount}}' "$CONTAINER_NAME" 2>/dev/null || true)"
    [[ "$state" == "true 0" ]] || { echo "  FAILED: container state is '$state' (running, restarts)" >&2; return 1; }
    echo "  ok: still running, no restarts" >&2
}

# Copies the data volume to a tarball while the container is stopped, so a rollback can undo
# whatever the new version changed in it (a database migration, say). Prints the tarball's path.
# It holds the pairing token and the license, so only this user can read it.
backup_volume() {
    local image="$1" name
    mkdir -p "$BACKUP_DIR"
    chmod 700 "$BACKUP_DIR"
    name="$DATA_VOLUME-$(date +%Y%m%d-%H%M%S).tar.gz"
    docker run --rm --network none --user 0:0 --entrypoint sh \
        -v "$DATA_VOLUME:/data:ro" -v "$BACKUP_DIR:/backup" "$image" \
        -c "tar czf /backup/$name -C /data . && chown $(id -u):$(id -g) /backup/$name && chmod 600 /backup/$name" >&2 \
        || die "could not back up volume $DATA_VOLUME, so nothing was deployed (the old container is stopped: docker start $CONTAINER_NAME)"
    log "Backed up $DATA_VOLUME to $BACKUP_DIR/$name"
    echo "$BACKUP_DIR/$name"
}

restore_volume() {
    local file="$1" image="$2"
    tar tzf "$file" >/dev/null || die "backup $file is unreadable, so the volume was not restored"
    log "Restoring $DATA_VOLUME from $file"
    docker run --rm --network none --user 0:0 --entrypoint sh \
        -v "$DATA_VOLUME:/data" -v "$file:/backup.tar.gz:ro" "$image" \
        -c 'find /data -mindepth 1 -delete && tar xzpf /backup.tar.gz -C /data' >&2 \
        || die "restoring $DATA_VOLUME from $file failed"
}

# Removes old images this script built, whose tags look like <upstream commit>-<patch hash>. Keeps
# the newest KEEP_IMAGES, and always the running one. Other tags (latest, or tags made by hand)
# are never touched.
prune_images() {
    local running="$1" t kept=0
    while read -r t; do
        if [[ "$IMAGE_NAME:$t" == "$running" ]] || (( kept < KEEP_IMAGES )); then
            kept=$((kept + 1))
            continue
        fi
        log "Removing old image $IMAGE_NAME:$t"
        docker rmi "$IMAGE_NAME:$t" >/dev/null || true
    done < <(docker images "$IMAGE_NAME" --format '{{.CreatedAt}}	{{.Tag}}' | sort -r | cut -f2 \
        | grep -E '^[0-9a-f]{10}-[0-9a-f]{8}$' || true)
}

prune_backups() {
    local f
    while read -r f; do
        [[ -n "$f" ]] && rm -f -- "$f"
    done < <(ls -1r "$BACKUP_DIR/$DATA_VOLUME-"*.tar.gz 2>/dev/null | tail -n "+$((KEEP_BACKUPS + 1))")
}

# ---------------------------------------------------------------------------------------------
# install-updater

install_updater() {
    if [[ -n "$DEPLOY_HOST" ]]; then
        # The server builds whatever patches it was given last. Refuse to hand it a patch set that
        # is not deployed yet: it would deploy it on its own at the next run.
        local running
        running="$(ssh_host "docker inspect -f '{{.Config.Image}}' $(printf %q "$CONTAINER_NAME")" 2>/dev/null || true)"
        if [[ -n "$running" && "${running##*-}" != "$(patch_hash)" && -z "$DEPLOY_NOW" ]]; then
            die "the patches here (hash $(patch_hash)) are not the ones $DEPLOY_HOST runs ($running).
Deploy them first, or pass --now to let its next automatic update deploy them."
        fi
        sync_to_host
        ssh_host "$(printf 'TV_HOST=%q TV_APP_ID=%q TRAILER_CLIENTS=%q BUILD_MEMORY=%q CONTAINER_NAME=%q DATA_VOLUME=%q IMAGE_NAME=%q KEEP_IMAGES=%q' \
            "$TV_HOST" "$TV_APP_ID" "$TRAILER_CLIENTS" "${BUILD_MEMORY:-4g}" "$CONTAINER_NAME" "$DATA_VOLUME" "$IMAGE_NAME" "$KEEP_IMAGES") \
            $(printf %q "$REMOTE_DIR")/deploy.sh install-updater"
        return
    fi

    command -v systemctl >/dev/null || die "systemd is needed for the timer"
    if [[ ! -f "$ROOT/deploy.env" ]]; then
        log "Writing $ROOT/deploy.env"
        cat > "$ROOT/deploy.env" <<EOF
# Written by deploy.sh install-updater: this machine builds and runs the server itself.
DEPLOY_HOST=
CONTAINER_NAME=$CONTAINER_NAME
DATA_VOLUME=$DATA_VOLUME
IMAGE_NAME=$IMAGE_NAME
KEEP_IMAGES=$KEEP_IMAGES
BUILD_MEMORY=${BUILD_MEMORY:-4g}
TV_HOST=$TV_HOST
TV_APP_ID=$TV_APP_ID
TRAILER_CLIENTS=$TRAILER_CLIENTS
EOF
    fi
    if [[ "$(loginctl show-user "$(id -un)" -p Linger --value 2>/dev/null)" != "yes" ]]; then
        echo "Note: lingering is off for $(id -un), so the timer only runs while you are logged in." >&2
        echo "      To fix: sudo loginctl enable-linger $(id -un)" >&2
    fi
    local unit dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
    mkdir -p "$dir"
    for unit in grayjay-update.service grayjay-update.timer; do
        sed "s|%h/grayjay-server|$ROOT|g" "$ROOT/systemd/$unit" > "$dir/$unit"
    done
    systemctl --user daemon-reload
    systemctl --user enable --now grayjay-update.timer >/dev/null 2>&1
    log "Installed grayjay-update.timer. Log: $ROOT/update.log"
    systemctl --user list-timers grayjay-update.timer --no-pager >&2
}

# ---------------------------------------------------------------------------------------------

case "$step" in
    build) build ;;
    deploy) deploy ;;
    all) build; deploy ;;
    tag) fetch_upstream; resolve_upstream; image_tag ;;
    in-use)
        if [[ -n "$DEPLOY_HOST" ]]; then
            ssh_host "$(printf %q "$REMOTE_DIR")/deploy.sh in-use"
        elif reason="$(in_use)"; then
            echo "In use: $reason"
        else
            echo "Not in use."; exit 1
        fi
        ;;
    install-updater) install_updater ;;
esac
