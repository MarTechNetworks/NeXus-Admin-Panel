#!/bin/bash
# Roll the admin console back to the previous release, with no pull and no registry.
# Usage: ./deploy-rollback.sh
#
# deploy-zero-downtime.sh stops the retired release and renames it to
# nexus-admin-prev instead of removing it. This starts that container, health-
# checks it, flips Traefik to it, confirms the flip through Traefik's own API and
# the public hostname, and only then stops the current one. The two names are
# swapped at the end, so the state looks exactly like a normal deploy left it:
# the next deploy works as usual, and running this again undoes the rollback.
#
# Sibling of Frontend/deploy-rollback.sh; ported from the pms rollback.

set -e

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

CONTAINER=nexus-admin
PREV=nexus-admin-prev
UPSTREAM_FILE=${UPSTREAM_FILE:-/etc/traefik/dynamic/nexus-admin-upstream.yml}
TRAEFIK_API=${TRAEFIK_API:-http://127.0.0.1:8099}
TRAEFIK_SERVICE=${TRAEFIK_SERVICE:-nexus-admin}
PUBLIC_HOST=${PUBLIC_HOST:-admin.nexus-web3.com}

# The host lock every deploy takes. No freeze check on purpose: a freeze is
# exactly when someone may need to roll back.
LOCK_FILE=${LOCK_FILE:-/var/lock/nexus-deploy.lock}
exec 9>"$LOCK_FILE" || { echo -e "${RED}Error: cannot open $LOCK_FILE${NC}"; exit 1; }
if ! flock -w "${LOCK_WAIT:-900}" 9; then
    echo -e "${RED}✗ Timed out waiting for the host deploy lock${NC}"
    exit 1
fi

echo -e "${GREEN}=== Admin rollback ===${NC}"

if ! docker ps -a --format '{{.Names}}' | grep -qx "$PREV"; then
    echo -e "${RED}✗ $PREV does not exist - nothing to roll back to.${NC}"
    echo -e "${YELLOW}  Redeploy a previous image instead:${NC}"
    echo -e "${YELLOW}    docker images ghcr.io/martechnetworks/nexus-admin${NC}"
    exit 1
fi

# The live port is where Traefik sends traffic now; the previous release was
# published on the other half of the 3020/3030 pair.
LIVE_PORT=$(sed -n 's|^[[:space:]]*-[[:space:]]*url:[[:space:]]*"http://127\.0\.0\.1:\([0-9]\{1,\}\)".*|\1|p' \
              "$UPSTREAM_FILE" 2>/dev/null | head -1)
case "$LIVE_PORT" in
    3020) PREV_PORT=3030 ;;
    3030) PREV_PORT=3020 ;;
    *) echo -e "${RED}✗ $UPSTREAM_FILE points at :${LIVE_PORT:-<none>}, expected 3020 or 3030${NC}"; exit 1 ;;
esac
BOUND=$(docker inspect -f '{{range $p, $b := .HostConfig.PortBindings}}{{range $b}}{{.HostPort}}{{end}}{{end}}' "$PREV" 2>/dev/null || true)
if [ -n "$BOUND" ] && [ "$BOUND" != "$PREV_PORT" ]; then
    echo -e "${RED}✗ $PREV is published on :$BOUND, but :$LIVE_PORT is live and the pair is 3020/3030${NC}"
    echo -e "${YELLOW}  Not guessing. Inspect: docker ps -a --filter name=nexus-admin${NC}"
    exit 1
fi

echo -e "${YELLOW}[1/4] Starting $PREV on :$PREV_PORT${NC}"
echo -e "${YELLOW}  image: $(docker inspect -f '{{.Config.Image}}' "$PREV")${NC}"
docker start "$PREV" >/dev/null

echo -e "${YELLOW}[2/4] Health checking...${NC}"
HEALTHY=false
for i in $(seq 1 20); do
    if curl -sf --max-time 3 "http://127.0.0.1:$PREV_PORT/login" >/dev/null 2>&1; then
        HEALTHY=true
        break
    fi
    echo "Attempt $i/20 failed, retrying in 3s..."
    sleep 3
done
if [ "$HEALTHY" != "true" ]; then
    docker logs "$PREV" --tail 50
    docker stop "$PREV" >/dev/null 2>&1 || true
    echo -e "${RED}✗ Previous release is not healthy - traffic NOT switched, current one still serving${NC}"
    exit 1
fi

# Same file format as write_upstream in deploy-zero-downtime.sh.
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

confirm_switch() {
    local want="http://127.0.0.1:$1" i got
    for i in $(seq 1 30); do
        got=$(curl -fsS --max-time 5 "$TRAEFIK_API/api/http/services/${TRAEFIK_SERVICE}@file" 2>/dev/null \
                | jq -r '.loadBalancer.servers[0].url // empty' 2>/dev/null || true)
        if [ "$got" = "$want" ] \
           && curl -fsS -o /dev/null --max-time 10 \
                --resolve "$PUBLIC_HOST:443:127.0.0.1" \
                "https://$PUBLIC_HOST:443/login" 2>/dev/null; then
            return 0
        fi
        sleep 1
    done
    return 1
}

echo -e "${YELLOW}[3/4] Switching traffic to :$PREV_PORT...${NC}"
write_upstream "$PREV_PORT"
if ! confirm_switch "$PREV_PORT"; then
    echo -e "${RED}✗ Traefik did not take up :$PREV_PORT - reverting to :$LIVE_PORT${NC}"
    write_upstream "$LIVE_PORT"
    docker stop "$PREV" >/dev/null 2>&1 || true
    echo -e "${YELLOW}  curl -s $TRAEFIK_API/api/http/services/${TRAEFIK_SERVICE}@file | jq${NC}"
    echo -e "${YELLOW}  docker logs nexus-traefik --tail 50${NC}"
    exit 1
fi
echo -e "${GREEN}✓ Traefik is serving the previous release on :$PREV_PORT${NC}"

echo -e "${YELLOW}[4/4] Retiring the release being rolled back...${NC}"
if docker ps -a --format '{{.Names}}' | grep -qx "$CONTAINER"; then
    docker update --restart no "$CONTAINER" >/dev/null 2>&1 || true
    docker stop "$CONTAINER" >/dev/null 2>&1 || true
    docker rename "$CONTAINER" "$CONTAINER-swap"
fi
docker rename "$PREV" "$CONTAINER"
docker update --restart unless-stopped "$CONTAINER" >/dev/null
if docker ps -a --format '{{.Names}}' | grep -qx "$CONTAINER-swap"; then
    docker rename "$CONTAINER-swap" "$PREV"
fi

echo -e "${GREEN}=== Rollback complete: previous release live on :$PREV_PORT ===${NC}"
echo -e "${YELLOW}  Undo with: $0${NC}"
