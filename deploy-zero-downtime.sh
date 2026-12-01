#!/bin/bash
# Zero-downtime admin-console deployment for the Nexus VPS.
# Usage: ./deploy-zero-downtime.sh <image>
# Example: ./deploy-zero-downtime.sh ghcr.io/martechnetworks/nexus-admin:<sha>
#
# Sibling of Frontend/deploy-zero-downtime.sh, and deliberately near-identical to
# it: the disk-hygiene half is the same code, so a fix found in one is obviously
# portable to the other. Keep them in step.
#
# What this replaces: the workflow used to run `docker compose stop admin && rm
# -f && up -d`, which is a hard outage for however long the new image takes to
# boot (~15-30s), and `docker image prune -f`, which only ever removes *dangling*
# images and so reclaimed nothing at all from a repo whose tags are all named.

set -e

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

if [ $# -ne 1 ]; then
    echo -e "${RED}Usage: $0 <image>${NC}"
    exit 1
fi

NEW_IMAGE=$(echo "$1" | tr '[:upper:]' '[:lower:]')

CONTAINER=nexus-admin
NETWORK=${NETWORK:-martech-network}

# ── The traffic switch ──────────────────────────────────────────────────────
# Replaces /etc/nginx/conf.d/nexus-admin-upstream.conf and the
# `nginx -t && nginx -s reload` that followed it. Traefik's file provider
# watches /etc/traefik/dynamic, so rewriting this file IS the switch -- adopted
# in about a second, with no signal and no worker drain, and requests already
# in flight finish against the old port.
UPSTREAM_FILE=${UPSTREAM_FILE:-/etc/traefik/dynamic/nexus-admin-upstream.yml}
TRAEFIK_API=${TRAEFIK_API:-http://127.0.0.1:8099}
TRAEFIK_SERVICE=${TRAEFIK_SERVICE:-nexus-admin}
TRAEFIK_ROUTER=${TRAEFIK_ROUTER:-admin}
PUBLIC_HOST=${PUBLIC_HOST:-admin.nexus-web3.com}

# Optional. The console is a pure client-side caller of the public API and every
# value it needs is a NEXT_PUBLIC_* baked in at image build time (see
# admin/Dockerfile), so there is normally nothing to inject at runtime. Honoured
# if the file exists so a one-off override does not require editing this script.
ENV_FILE=${ENV_FILE:-/var/www/nexus-admin/.env}

# Resource ceiling, carried over from docker-compose.production.yml. Dropping it
# when moving off compose would be a silent regression: this box also runs the
# backend, Postgres, Redis, IPFS and the public frontend.
#
# --memory-swap equal to --memory disables swap for the container (Docker's
# default lets it page out up to its ceiling again); the reservation is what
# the kernel tries to keep resident for it under host pressure. Both ported from
# the pms deploy.
MEMORY_LIMIT=${MEMORY_LIMIT:-512m}
MEMORY_RESERVATION=${MEMORY_RESERVATION:-128m}
CPU_LIMIT=${CPU_LIMIT:-0.5}

# How many tagged images per repo to retain after a successful deploy. This is a
# disk budget, not a preference: two is the live image plus one rollback target.
KEEP_IMAGES=${KEEP_IMAGES:-2}

# Free space, in GB, the pull must have before it is allowed to start. A pull
# writes the compressed layers and then extracts them, so the peak is well above
# what the new layers finally occupy.
MIN_FREE_GB=${MIN_FREE_GB:-2}

# Registry namespace this host deploys. Reclaim sweeps every repo under it, not
# only the one being deployed: backend, frontend and admin share this
# filesystem, so surplus frontend images are just as able to wedge an admin
# deploy as its own.
MANAGED_IMAGE_PREFIX=${MANAGED_IMAGE_PREFIX:-ghcr.io/martechnetworks}

# Host-wide deploy lock.
#
# GitHub Actions scopes `concurrency` per repository, and this box takes
# backend, frontend and admin deploys. When one pipeline reaches its image
# cleanup while another is mid `docker pull`, containerd's GC can collect the
# lease protecting the incoming, still-untagged layers and the pull dies with
# `lease does not exist: not found`. The lock lives on the host because the host
# is the only thing the pipelines share -- it is worthless unless they ALL take
# the same path, so this file name must match the frontend script's exactly.
LOCK_FILE=${LOCK_FILE:-/var/lock/nexus-deploy.lock}
LOCK_WAIT=${LOCK_WAIT:-900}

# Deploy freeze. One file on the host stops every NeXus deploy (backend,
# frontend, admin) before anything is pulled or touched, so an incident can be
# investigated without a pipeline replacing the container under it:
#   echo "reason" > /etc/nexus/DEPLOY_FREEZE      (rm it to resume)
FREEZE_FILE=${FREEZE_FILE:-/etc/nexus/DEPLOY_FREEZE}
if [ -f "$FREEZE_FILE" ]; then
    echo -e "${RED}✗ Deploys are frozen: $(cat "$FREEZE_FILE" 2>/dev/null)${NC}"
    echo -e "${YELLOW}  Remove $FREEZE_FILE on the host to resume.${NC}"
    exit 1
fi

exec 9>"$LOCK_FILE" || { echo -e "${RED}Error: cannot open $LOCK_FILE${NC}"; exit 1; }
echo -e "${YELLOW}Acquiring host deploy lock...${NC}"
if ! flock -w "$LOCK_WAIT" 9; then
    echo -e "${RED}✗ Timed out after ${LOCK_WAIT}s waiting for another deploy${NC}"
    exit 1
fi
echo -e "${GREEN}✓ Deploy lock acquired${NC}"

# Memory-pressure gate.
#
# The lock serialises deploys, but a deploy that starts while the host is still
# paging from the previous one stacks another old+new pair on top. On the pms
# test host four deploys in 18 minutes did exactly that and the box needed a
# hard reboot.
#
# The number is /proc/pressure/memory (PSI), not free memory: it is the kernel's
# own measure of time tasks spent stalled on memory. Wait up to MEM_PSI_WAIT for
# `full avg60` to drop under MEM_PSI_MAX, then proceed regardless -- a deploy
# that never runs is a broken pipeline, a slow one is not.
MEM_PSI_MAX="${MEM_PSI_MAX:-25}"
MEM_PSI_WAIT="${MEM_PSI_WAIT:-300}"
if [ -r /proc/pressure/memory ]; then
    psi_full_avg60() {
        sed -n 's/^full .*avg60=\([0-9.]*\).*/\1/p' /proc/pressure/memory | cut -d. -f1
    }
    psi_waited=0
    while [ "$(psi_full_avg60)" -ge "$MEM_PSI_MAX" ] 2>/dev/null; do
        if [ "$psi_waited" -ge "$MEM_PSI_WAIT" ]; then
            echo -e "${YELLOW}⚠ Host still under memory pressure after ${MEM_PSI_WAIT}s (full avg60=$(psi_full_avg60)%) - proceeding anyway${NC}"
            free -m | sed 's/^/    /'
            break
        fi
        if [ "$psi_waited" -eq 0 ]; then
            echo -e "${YELLOW}Host under memory pressure (full avg60=$(psi_full_avg60)%, limit ${MEM_PSI_MAX}%) - waiting for it to settle...${NC}"
        fi
        sleep 15
        psi_waited=$((psi_waited + 15))
    done
    echo -e "${GREEN}✓ Memory pressure OK (full avg60=$(psi_full_avg60)%, MemAvailable $(awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo) MB)${NC}"
fi

# ── Refuse to deploy if the proxy half of the swap is not there ──────────────
#
# This guard exists because its absence caused an outage on the frontend, whose
# script is this script's sibling. The Traefik version reached a host still
# running nginx: it started the new container, health-checked it fine, wrote a
# Traefik service file nothing was reading, could not confirm the flip, took its
# revert path -- which could not confirm either -- and then removed the container
# it had just started, leaving the old proxy pointing at an empty port.
#
# So: establish that the thing we switch traffic with is running and actually
# routing this hostname, BEFORE pulling, starting or writing anything.
# Mirrors require_traefik_service in Backend/deploy/deploy.sh.
require_traefik() {
    local routed
    if ! curl -fsS --max-time 5 "$TRAEFIK_API/ping" >/dev/null 2>&1; then
        echo -e "${RED}✗ Traefik is not answering on $TRAEFIK_API${NC}"
        echo -e "${GREEN}  Nothing has changed - whatever is serving now keeps serving.${NC}"
        echo -e "${YELLOW}  This script switches traffic by rewriting${NC}"
        echo -e "${YELLOW}    $UPSTREAM_FILE${NC}"
        echo -e "${YELLOW}  which only works once the host has been migrated off nginx:${NC}"
        echo -e "${YELLOW}    /root/traefik-migration/cutover.sh status${NC}"
        return 1
    fi
    routed=$(curl -fsS --max-time 5 "$TRAEFIK_API/api/http/routers/${TRAEFIK_ROUTER}@file" 2>/dev/null \
               | jq -r '.service // empty' 2>/dev/null || true)
    if [ "$routed" != "$TRAEFIK_SERVICE" ]; then
        echo -e "${RED}✗ Traefik router '${TRAEFIK_ROUTER}@file' routes to '${routed:-<missing>}', not '$TRAEFIK_SERVICE'${NC}"
        echo -e "${GREEN}  Nothing has changed.${NC}"
        echo -e "${YELLOW}  Routers must reference the service BY NAME - see${NC}"
        echo -e "${YELLOW}  infrastructure/traefik/dynamic/routers.yml${NC}"
        return 1
    fi
    echo -e "${GREEN}✓ Traefik routes '${TRAEFIK_ROUTER}' → '$TRAEFIK_SERVICE' - the flip is wired${NC}"
}
require_traefik

# ---------------------------------------------------------------- disk hygiene

# Run as root: directly when the deploy user is root, through passwordless sudo
# otherwise. Never prompts -- a deploy must not hang on a password.
as_root() {
    if [ "$(id -u)" -eq 0 ]; then "$@"; else sudo -n "$@"; fi
}

# Where the pulled layers actually land.
#
# `docker info` reports /var/lib/docker, but on the containerd snapshotter the
# content store and snapshots live under containerd's root, which can be moved
# to another disk in /etc/containerd/config.toml (`root = ...`). The pms host did
# exactly that, and `df /var/lib` then answered for the wrong disk. Read the path
# from the config; the default is the fallback.
containerd_root() {
    local root
    root=$(sed -n 's/^[[:space:]]*root[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' \
        /etc/containerd/config.toml 2>/dev/null | head -1)
    printf '%s\n' "${root:-/var/lib/containerd}"
}

# Bytes available for a pull: the smaller of the two filesystems Docker writes
# to. The pull needs the containerd root; starting the container still writes
# metadata and its stdout log under /var/lib/docker. On one disk both agree.
free_bytes() {
    local a b
    a=$(df -B1 --output=avail "$(containerd_root)" 2>/dev/null | tail -1)
    b=$(df -B1 --output=avail /var/lib/docker 2>/dev/null | tail -1)
    a=${a:-0}; b=${b:-0}
    if [ "$a" -lt "$b" ]; then printf '%s\n' "$a"; else printf '%s\n' "$b"; fi
}

human_gb() {
    awk -v b="${1:-0}" 'BEGIN { printf "%.1fGB", b / 1073741824 }'
}

# Every image ID a container still points at. Matching on the tag string alone
# is not enough: a container created from a tag that has since been re-pointed
# still pins the old ID.
in_use_image_ids() {
    docker ps -a -q | xargs -r docker inspect --format '{{.Image}}' 2>/dev/null | sort -u
}

# Tags of $repo, newest first.
#
# Explicitly NOT `docker images`' default order. That sorts on the image's
# *created* timestamp, which is not trustworthy -- consecutive tags can carry
# identical timestamps and come back in either order. A keep-N cut on that is a
# coin flip that can retain the older image and delete the newer one.
#
# These tags are commit SHAs, which carry no ordering, so fall back to the
# image's creation time only as a tiebreak and never let `latest` be surplus.
repo_tags_newest_first() {
    docker images "$1" --format '{{.Tag}}\t{{.ID}}\t{{.CreatedAt}}' \
        | grep -v '^<none>' \
        | while IFS=$'\t' read -r tag id created; do
            case "$tag" in
                latest) printf '9999-99-99\t%s:%s\n' "$1" "$tag" ;;
                *)      printf '%s\t%s:%s\n' "$created" "$1" "$tag" ;;
            esac
        done \
        | sort -k1,1r \
        | cut -f2
}

# Image IDs of the surplus tags of $repo -- everything outside the newest $keep.
surplus_image_ids() {
    local repo="$1" keep="$2"
    repo_tags_newest_first "$repo" \
        | tail -n +"$((keep + 1))" \
        | while read -r ref; do
            docker image inspect --format '{{.Id}}' "$ref" 2>/dev/null
        done
}

# Drop all but the newest $keep tags of $repo, skipping any image a container
# still references -- the live container and the idle rollback target.
#
# `docker image prune -f` only ever removed *dangling* images. Every tag here is
# a named SHA, so it reclaims nothing while still triggering the containerd GC
# sweep that races concurrent pulls. Remove named tags instead.
cleanup_old_images() {
    local repo="$1"
    local keep="${2:-2}"
    local in_use_ids
    in_use_ids=$(in_use_image_ids)

    # Same ordering as surplus_image_ids, and it has to stay that way: if the two
    # disagree about which tags are surplus, release_stale_pins can drop a
    # container guarding an image this then decides to keep.
    repo_tags_newest_first "$repo" \
        | tail -n +"$((keep + 1))" \
        | while read -r ref; do
            local id
            id=$(docker image inspect --format '{{.Id}}' "$ref" 2>/dev/null)
            if [ -n "$id" ] && printf '%s\n' "$in_use_ids" | grep -qxF "$id"; then
                echo -e "  ${YELLOW}pinned by a container, kept: $ref${NC}"
            elif docker rmi "$ref" >/dev/null 2>&1; then
                echo -e "  ${GREEN}removed: $ref${NC}"
            else
                echo -e "  ${YELLOW}skipped: $ref${NC}"
            fi
        done
}

# Remove stopped containers that pin an image we are trying to drop anyway.
#
# cleanup_old_images refuses to remove any image a container references, and
# nothing in the pipeline ever removes a stopped container -- so one leftover
# pins its whole image forever and permanently shrinks the disk budget.
#
# The keep-N window is the safety rule that makes this safe to automate. A
# stopped container whose image is still retained is the rollback target and is
# left strictly alone. Only one pinning an image already outside the window is
# removed: it has nothing left to roll back to, because the image it needs is
# being deleted in the very next step. Running containers are never considered.
release_stale_pins() {
    local repo="$1" keep="$2"
    local surplus_ids
    surplus_ids=$(surplus_image_ids "$repo" "$keep")
    [ -n "$surplus_ids" ] || return 0

    docker ps -a --filter status=exited --filter status=created --filter status=dead \
              --format '{{.ID}} {{.Names}}' \
        | while read -r cid cname; do
            local id
            id=$(docker inspect --format '{{.Image}}' "$cid" 2>/dev/null) || continue
            if printf '%s\n' "$surplus_ids" | grep -qxF "$id" \
               && docker rm -f "$cid" >/dev/null 2>&1; then
                echo -e "  ${GREEN}removed stopped container pinning a dropped image: $cname${NC}"
            fi
        done
}

# Non-Docker residue on the deploy host.
#
# Docker reclaim can free exactly zero bytes and the disk still be full: on the
# pms host every image was inside the keep-N window and every container holding
# one was running, while the space had gone to things no pipeline ever looked at.
# Everything swept here is already-consumed by construction -- a package cache,
# a log nobody reads. None of it is state.
reclaim_host_space() {
    # .deb archives for packages that are already installed.
    as_root apt-get clean >/dev/null 2>&1 || true

    # npm's global cache under root. No pipeline writes it; the occasional
    # root-run npm/npx on the host does, and nothing reads it back.
    as_root rm -rf /root/.npm/_cacache >/dev/null 2>&1 || true

    # Container stdout logs for containers no pipeline recreates. The app
    # containers get max-size/max-file at `docker run` and rotate themselves;
    # Postgres, Redis, IPFS and Traefik were started by hand with the daemon's
    # default json-file driver, which has no cap at all. Truncating a live
    # json.log in place is safe: the daemon holds the fd open and resumes at
    # offset zero. Only files past 20MB are touched.
    as_root find /var/lib/docker/containers -name '*-json.log' -size +20M \
        -exec truncate -s 0 {} \; >/dev/null 2>&1 || true
}

# Free space without touching anything a *running* container references. Safe to
# call at any point, including before the pull -- every stage is a no-op when
# there is nothing to take.
#
# Pass "aggressive" to also break stale pins and sweep unmanaged images. That
# escalation only runs when the alternative is refusing to deploy at all, so it
# is deliberately not the default for the routine post-deploy tidy.
reclaim_disk() {
    local aggressive="${1:-}"
    echo -e "${YELLOW}Reclaiming disk (before: $(human_gb "$(free_bytes)") free)...${NC}"

    # Untagged leftovers and the buildx cache. Nothing depends on either.
    docker image prune -f >/dev/null 2>&1 || true
    docker builder prune -f >/dev/null 2>&1 || true

    # Surplus tags of every repo this host deploys, not just the one being
    # deployed now. All three pipelines share this filesystem and the host lock
    # above serialises them, so it is safe for whichever runs to tidy the rest.
    local repo
    for repo in $(docker images --format '{{.Repository}}' \
                    | grep -F "$MANAGED_IMAGE_PREFIX/" | sort -u); do
        # `if`, not `[ ... ] && ...`: under `set -e` a bare AND-list that fails
        # its test exits the whole script.
        if [ -n "$aggressive" ]; then
            release_stale_pins "$repo" "$KEEP_IMAGES"
        fi
        cleanup_old_images "$repo" "$KEEP_IMAGES"
    done

    if [ -n "$aggressive" ]; then
        journalctl --vacuum-size=200M >/dev/null 2>&1 || true

        # Non-Docker space. In the aggressive branch only: it is residue, but
        # the routine post-deploy tidy should not go deleting outside Docker.
        reclaim_host_space

        # Unreferenced images from OUTSIDE the managed namespace: a base image
        # left behind by a manual build, a stale buildkit.
        #
        # Deliberately NOT `docker image prune -a -f`. A retained keep-N image
        # has no container attached by definition -- that is the entire point of
        # retaining it -- so a blanket -a prune removes precisely what
        # KEEP_IMAGES exists to protect. Managed repos are governed by
        # cleanup_old_images above and nothing else.
        local unref_in_use ref id
        unref_in_use=$(in_use_image_ids)
        docker images --format '{{.Repository}}:{{.Tag}}' \
            | grep -v '^<none>' | grep -v ':<none>$' \
            | grep -v "^$MANAGED_IMAGE_PREFIX/" \
            | while read -r ref; do
                id=$(docker image inspect --format '{{.Id}}' "$ref" 2>/dev/null) || continue
                if [ -n "$id" ] && printf '%s\n' "$unref_in_use" | grep -qxF "$id"; then
                    continue
                fi
                if docker rmi "$ref" >/dev/null 2>&1; then
                    echo -e "  ${GREEN}removed unreferenced image: $ref${NC}"
                fi
            done
    fi

    echo -e "${GREEN}✓ Reclaim done (after: $(human_gb "$(free_bytes)") free)${NC}"
}

# Refuse to start a pull that cannot fit.
#
# Cleanup used to run only on the last line of a *successful* deploy, while the
# pull is step 1. So the first deploy too big to fit dies at the pull and never
# reaches cleanup -- and so does every deploy after it. The disk can never
# recover on its own. Reclaiming before the pull breaks that cycle; failing here
# rather than mid-extract leaves the running container untouched.
ensure_disk_space() {
    local need=$((MIN_FREE_GB * 1073741824))
    local avail
    avail=$(free_bytes)

    if [ "${avail:-0}" -ge "$need" ]; then
        echo -e "${GREEN}✓ Disk OK ($(human_gb "$avail") free, need ${MIN_FREE_GB}GB)${NC}"
        return 0
    fi

    echo -e "${YELLOW}Only $(human_gb "$avail") free, need ${MIN_FREE_GB}GB${NC}"
    reclaim_disk aggressive
    avail=$(free_bytes)
    if [ "${avail:-0}" -ge "$need" ]; then
        return 0
    fi

    # Warn, do not block.
    #
    # The shortfall is a *prediction* that the pull will not fit, and on the pms
    # host that prediction was wrong often enough to be worse than the failure it
    # guarded against: it refused a deploy at 1.3GB that would have fitted. The
    # original reason for blocking -- a run dying mid-extract and nothing ever
    # cleaning up after it -- is closed independently by the on_exit trap, which
    # reclaims aggressively after any failed run. So a pull that really does not
    # fit now fails at the pull, is retried, leaves the live container serving,
    # and cleans up after itself.
    echo -e "${YELLOW}  Proceeding anyway - the pull may still fit, and a failed one${NC}"
    echo -e "${YELLOW}  reclaims on exit. Current image holders, for the record:${NC}"
    docker ps -a --format '    {{.Names}}  ->  {{.Image}}  ({{.Status}})'
    echo -e "${YELLOW}  If one of these is a manual/scratch container: docker rm -f <name>${NC}"
    return 0
}

pull_with_retry() {
    local image="$1" attempt=1 max=3
    while true; do
        if docker pull "$image"; then
            return 0
        fi
        if [ "$attempt" -ge "$max" ]; then
            echo -e "${RED}✗ Pull failed after $max attempts${NC}"
            return 1
        fi
        echo -e "${YELLOW}Pull failed (attempt $attempt/$max), retrying in $((attempt * 10))s...${NC}"
        sleep $((attempt * 10))
        attempt=$((attempt + 1))
    done
}

# Tell the kernel which container to kill when the HOST runs out of memory.
#
# A global OOM, as opposed to a cgroup one, ignores every --memory ceiling and
# kills the largest process on the machine. On the pms host that was the
# database, mid-cutover, and the whole API 500'd until it came back. A deploy
# briefly runs old and new side by side, which is exactly that peak.
#
# oom_score_adj biases the choice: negative for whatever losing is an outage,
# positive for what is retried or re-fetched. Applied live to every pid in each
# container's cgroup, and never allowed to fail a deploy.
#
# Shared verbatim with Frontend/deploy-zero-downtime.sh and Backend/deploy/deploy.sh.
oom_bias_for() {
    case "$1" in
        nexus-postgres|postgres*)                       echo -900 ;;
        nexus-redis|redis*)                             echo -800 ;;
        nexus-traefik|traefik)                          echo -700 ;;
        nexus-backend|nexus-backend-new)                echo -500 ;;
        nexus-frontend*|nexus-admin|nexus-admin-new)    echo -300 ;;
        ipfs-node|ipfs*)                                echo 500 ;;
        *) echo "" ;;
    esac
}

ensure_oom_priorities() {
    local name bias cid procs pid applied=0

    if ! as_root true 2>/dev/null; then
        echo -e "${YELLOW}  ⚠ Not root and no passwordless sudo - OOM priorities left at the kernel default${NC}"
        return 0
    fi

    while read -r name; do
        [ -n "$name" ] || continue
        bias=$(oom_bias_for "$name")
        [ -n "$bias" ] || continue

        cid=$(docker inspect -f '{{.Id}}' "$name" 2>/dev/null) || continue
        procs=/sys/fs/cgroup/system.slice/docker-$cid.scope/cgroup.procs
        if as_root test -r "$procs" 2>/dev/null; then
            for pid in $(as_root cat "$procs" 2>/dev/null); do
                echo "$bias" | as_root tee "/proc/$pid/oom_score_adj" >/dev/null 2>&1 || true
            done
        else
            pid=$(docker inspect -f '{{.State.Pid}}' "$name" 2>/dev/null)
            if [ "${pid:-0}" -gt 0 ] 2>/dev/null; then
                echo "$bias" | as_root tee "/proc/$pid/oom_score_adj" >/dev/null 2>&1 || true
            fi
        fi
        applied=$((applied + 1))
    done <<< "$(docker ps --format '{{.Names}}')"

    echo -e "${GREEN}  ✓ OOM priorities set on $applied container(s); Postgres and Redis are last to be killed${NC}"
}

# Reclaim on the way out of a *failed* deploy too. A failure still leaves the
# freshly pulled image on disk, and that used to sit there until the next
# successful run -- which is precisely how a box wedges: once it is full no run
# can succeed and nothing ever cleans up again.
on_exit() {
    local rc=$?
    # DOCKER_ENV is a decrypted copy of the host env file; scrub it however we exit.
    if [ -n "${DOCKER_ENV:-}" ]; then rm -f "$DOCKER_ENV"; fi
    if [ "$rc" -ne 0 ]; then
        echo -e "${YELLOW}Deploy failed - reclaiming so this run's image does not block the next one...${NC}"
        reclaim_disk aggressive || true
    fi
}
trap on_exit EXIT

# ------------------------------------------------------------------- the swap

# Alternate between 3020 and 3030 each deploy (true blue-green). The container
# always listens on 3000 internally; it is the published HOST port that flips,
# which is why this reads the port map rather than a PORT env var the way the
# frontend script does.
LIVE_PORT=$(docker port "$CONTAINER" 3000/tcp 2>/dev/null | head -1 | sed 's/.*://' || true)
LIVE_PORT=${LIVE_PORT:-3020}
if [ "$LIVE_PORT" = "3020" ]; then STANDBY_PORT=3030; else STANDBY_PORT=3020; fi

echo -e "${GREEN}=== Zero-Downtime Admin Deployment ===${NC}"
echo -e "${YELLOW}Image: $NEW_IMAGE${NC}"
echo -e "${YELLOW}Live port: $LIVE_PORT  Standby port: $STANDBY_PORT${NC}"

# Deploy an image already in the local store instead of fetching it from ghcr.
# For the day CI cannot hand over an image but the host is healthy: build on the
# box, then `SKIP_PULL=true ./deploy-zero-downtime.sh <local-tag>`. Off by
# default, and never inferred from "the tag happens to exist locally": a normal
# deploy must always take the image CI actually published.
SKIP_PULL=${SKIP_PULL:-false}

if [ "$SKIP_PULL" = "true" ]; then
    echo -e "${YELLOW}[1/5] SKIP_PULL=true - using local image${NC}"
    if ! docker image inspect "$NEW_IMAGE" >/dev/null 2>&1; then
        echo -e "${RED}✗ SKIP_PULL=true but $NEW_IMAGE is not in the local image store${NC}"
        exit 1
    fi
    echo -e "${GREEN}✓ Found $NEW_IMAGE locally${NC}"
else
    echo -e "${YELLOW}[1/5] Pulling image...${NC}"
    # Logged in here, from the environment, rather than by CI pasting the token
    # into the SSH command line. Without GITHUB_TOKEN (a manual run) the host's
    # stored credentials are used as they are.
    if [ -n "${GITHUB_TOKEN:-}" ]; then
        echo "$GITHUB_TOKEN" | docker login ghcr.io -u "${GITHUB_ACTOR:-github-actions}" --password-stdin
    fi
    # This step used to go straight to the pull: no space check and no
    # pre-pull reclaim, unlike its frontend sibling.
    ensure_disk_space
    pull_with_retry "$NEW_IMAGE"
fi

echo -e "${YELLOW}[2/5] Starting new container on standby port $STANDBY_PORT...${NC}"

# The env file is optional here (see ENV_FILE above), so build the docker run
# arguments in an array rather than interpolating a possibly-empty --env-file.
ENV_ARGS=()
if [ -f "$ENV_FILE" ]; then
    DOCKER_ENV=$(mktemp)   # removed by on_exit
    grep -v '^#' "$ENV_FILE" | grep -v '^$' \
        | sed "s/^export //; s/='\(.*\)'$/=\1/; s/=\"\(.*\)\"$/=\1/" > "$DOCKER_ENV"
    ENV_ARGS=(--env-file "$DOCKER_ENV")
    echo -e "${YELLOW}Using runtime env file $ENV_FILE${NC}"
fi

docker rm -f "$CONTAINER-new" 2>/dev/null || true
# 127.0.0.1 in the publish spec, not a bare port: the edge proxy is the only
# thing that should be able to reach the console, and a bare `-p 3030:3000`
# would publish it on every interface. This is why the container is NOT on
# --network host the way the frontend's is -- host networking cannot bind to
# loopback only.
#
# It is also why Traefik itself runs on the host network: a bridged proxy cannot
# reach a port published on 127.0.0.1 at all. See
# infrastructure/traefik/docker-compose.yml.
docker run -d \
    --name "$CONTAINER-new" \
    --restart no \
    --network "$NETWORK" \
    -p "127.0.0.1:$STANDBY_PORT:3000" \
    --log-opt max-size=10m --log-opt max-file=3 \
    --memory "$MEMORY_LIMIT" \
    --memory-swap "$MEMORY_LIMIT" \
    --memory-reservation "$MEMORY_RESERVATION" \
    --cpus "$CPU_LIMIT" \
    "${ENV_ARGS[@]}" \
    --health-cmd="wget --no-verbose --tries=1 --spider http://127.0.0.1:3000/login || exit 1" \
    --health-interval=30s \
    --health-timeout=10s \
    --health-retries=3 \
    --health-start-period=30s \
    "$NEW_IMAGE"

# Health-gate the cutover.
#
# This step did not exist: the script defined the --health-cmd above and then
# repointed the proxy immediately, without ever reading the result. A container that
# was still booting -- or one that would never come up at all, because the image
# was bad -- got production traffic the instant `docker run` returned, which is
# an outage the blue-green dance is specifically supposed to prevent.
#
# Polling curl from the host rather than `docker inspect .State.Health.Status`:
# the docker healthcheck is on a 30s interval with a 30s start period, so the
# first verdict is ~60s away even when the app is serving in 8s. Probing the
# published loopback port directly gets the same answer in ~1s and additionally
# proves the port publish itself works, which the in-container check cannot.
# The --health-cmd stays for the runtime signal `docker ps` reports afterwards.
echo -e "${YELLOW}[3/5] Health checking the new container...${NC}"
HEALTHY=false
for i in $(seq 1 20); do
    if curl -sf --max-time 3 "http://127.0.0.1:$STANDBY_PORT/login" >/dev/null 2>&1; then
        HEALTHY=true
        break
    fi
    echo "Attempt $i/20 failed, retrying in 3s..."
    sleep 3
done

if [ "$HEALTHY" != "true" ]; then
    docker logs "$CONTAINER-new" --tail 50
    docker rm -f "$CONTAINER-new"
    echo -e "${RED}✗ New container failed its health check${NC}"
    echo -e "${GREEN}  Nothing was switched - the old container is still serving.${NC}"
    exit 1
fi
echo -e "${GREEN}✓ New container is healthy${NC}"

# Stamp the OOM bias before this container takes traffic.
ensure_oom_priorities

# Point the Traefik service at $1. printf rather than a heredoc so no CRLF can
# reach the YAML if this file is ever edited on Windows. Mirrors
# infrastructure/traefik/dynamic/nexus-admin-upstream.yml.
write_upstream() {
    printf '%s\n' \
        '# OWNED BY admin/deploy-zero-downtime.sh -- hand edits are overwritten.' \
        '# Full commentary: infrastructure/traefik/dynamic/nexus-admin-upstream.yml' \
        'http:' \
        '  services:' \
        '    nexus-admin:' \
        '      loadBalancer:' \
        '        passHostHeader: true' \
        '        serversTransport: default@file' \
        '        servers:' \
        "          - url: \"http://127.0.0.1:$1\"" \
        > "$UPSTREAM_FILE"
}

traefik_target() {
    curl -fsS --max-time 5 "$TRAEFIK_API/api/http/services/${TRAEFIK_SERVICE}@file" 2>/dev/null \
        | jq -r '.loadBalancer.servers[0].url // empty' 2>/dev/null || true
}

# Confirm the flip against Traefik's runtime state AND end to end through the
# public hostname, as the frontend script does. Replaces `nginx -t`, which could
# only say the config parsed -- never that a reload had taken effect.
confirm_switch() {
    local want="http://127.0.0.1:$1" i
    for i in $(seq 1 30); do
        if [ "$(traefik_target)" = "$want" ] \
           && curl -fsS -o /dev/null --max-time 10 \
                --resolve "$PUBLIC_HOST:443:127.0.0.1" \
                "https://$PUBLIC_HOST:443/login" 2>/dev/null; then
            return 0
        fi
        sleep 1
    done
    return 1
}

echo -e "${YELLOW}[4/5] Switching traffic (zero downtime)...${NC}"
write_upstream "$STANDBY_PORT"

# Revert on an unconfirmed switch. The old container is still running and still
# published on $LIVE_PORT at this point -- it is retired in step 5 below -- so
# putting the file back actually restores service.
if ! confirm_switch "$STANDBY_PORT"; then
    echo -e "${RED}✗ Traefik did not take up :$STANDBY_PORT${NC}"
    write_upstream "$LIVE_PORT"
    if confirm_switch "$LIVE_PORT"; then
        echo -e "${GREEN}  Reverted - the old container on :$LIVE_PORT is serving again.${NC}"
    else
        echo -e "${RED}  Revert unconfirmed too. Inspect:${NC}"
        echo -e "${YELLOW}    curl -s $TRAEFIK_API/api/http/services/${TRAEFIK_SERVICE}@file | jq${NC}"
        echo -e "${YELLOW}    docker logs nexus-traefik --tail 50${NC}"
    fi
    # The new container is NOT removed here, and that is deliberate. It passed
    # its health check -- the proxy is what failed -- so throwing it away is how
    # a proxy problem turned into a site outage on the frontend once already.
    echo -e "${YELLOW}  $CONTAINER-new is left RUNNING and healthy on :$STANDBY_PORT.${NC}"
    echo -e "${YELLOW}  Finish the flip by hand once the proxy is sorted:${NC}"
    echo -e "${YELLOW}    sed -i 's|127.0.0.1:$LIVE_PORT|127.0.0.1:$STANDBY_PORT|' $UPSTREAM_FILE${NC}"
    echo -e "${YELLOW}    docker rm -f $CONTAINER && docker rename $CONTAINER-new $CONTAINER${NC}"
    exit 1
fi
echo -e "${GREEN}✓ Traefik is serving :$STANDBY_PORT${NC}"

echo -e "${YELLOW}[5/5] Retiring old container...${NC}"
# stop, then rename the retired one aside rather than removing it -- the frontend
# script's rollback posture, ported here. `docker rm` left nothing to go back to:
# recovering meant re-pulling the previous image, which is exactly what is not
# available on the deploy where the registry or the disk is the thing that broke.
#
# reclaim_disk below is written to respect this: the image the retired container
# pins sits inside the keep-N window, so cleanup_old_images reports it as
# "pinned by a container, kept". The previous generation's -prev is removed on
# the first line below, before this run's is created, so exactly one rollback
# generation is ever held -- which is what KEEP_IMAGES=2 budgets for.
docker rm -f "$CONTAINER-prev" 2>/dev/null || true
if docker ps -a --format '{{.Names}}' | grep -qx "$CONTAINER"; then
    # Clear the restart policy before stopping: it was created `unless-stopped`,
    # and a dockerd restart would otherwise resurrect it onto the port the new
    # container now owns, where it would lose the bind race silently.
    docker update --restart no "$CONTAINER" >/dev/null 2>&1 || true
    docker stop "$CONTAINER" >/dev/null 2>&1 || true
    docker rename "$CONTAINER" "$CONTAINER-prev" 2>/dev/null || true
fi
docker rename "$CONTAINER-new" "$CONTAINER"
docker update --restart unless-stopped "$CONTAINER"

echo -e "${GREEN}✓ Admin console live on port $STANDBY_PORT${NC}"
echo -e "${YELLOW}  Roll back to the previous release (no pull, no registry needed):${NC}"
echo -e "${YELLOW}    bash $(dirname "$0")/deploy-rollback.sh${NC}"

echo -e "${YELLOW}Cleaning up old Docker images (keeping newest $KEEP_IMAGES per repo)...${NC}"
reclaim_disk
echo -e "${GREEN}=== Deployment Complete ===${NC}"
