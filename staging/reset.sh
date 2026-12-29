#!/usr/bin/env bash
# Wipe the STAGING database and fill it with made-up data again. Prod is not touched.
#   sudo bash /tank/cartei-staging/staging/reset.sh [--yes]
set -euo pipefail

SRV_DIR="${CARTEI_STAGING_DIR:-/tank/cartei-staging}/staging"
TIMER="cartei-staging-update.timer"

info() { echo "[staging-reset] $*"; }
die()  { echo "[staging-reset] ERROR: $*" >&2; exit 1; }

# Wait up to 3 minutes for a command to succeed.
wait_for() {
    local what="$1" end=$((SECONDS + 180)); shift
    info "Waiting for $what..."
    until "$@"; do
        [ "$SECONDS" -lt "$end" ] || die "$what: not ready after 3 minutes (podman logs cartei-staging-migrate / cartei-staging-app)"
        sleep 2
    done
}
migrated() { [ "$(podman container inspect --format '{{.State.Status}} {{.State.ExitCode}}' cartei-staging-migrate 2>/dev/null)" = "exited 0" ]; }
app_up() {
    curl -fsS -o /dev/null -H "Host: cartei-staging.ca-hd.de" -H "X-Forwarded-Proto: https" \
        http://127.0.0.1:8001/version/ 2>/dev/null
}

[ -f "$SRV_DIR/.env" ] || die "$SRV_DIR/.env is missing"

if [ "${1:-}" != "--yes" ]; then
    read -r -p "Delete the staging database and seed it again? [y/N] " answer
    [ "$answer" = "y" ] || die "Cancelled."
fi

# The timer must not restart staging halfway through.
if systemctl is-active --quiet "$TIMER"; then
    systemctl stop "$TIMER"
    trap 'systemctl start "$TIMER"' EXIT
fi
systemctl stop cartei-staging-update.service   # one that is already running

systemctl stop cartei-staging.service
info "Deleting $SRV_DIR/data/postgres"
rm -rf "$SRV_DIR/data/postgres"
mkdir -p "$SRV_DIR/data/postgres"
systemctl start cartei-staging.service

wait_for "migrations" migrated
if [ -f "$SRV_DIR/vision.env" ]; then
    vision_pw="$(
        python3 - "$SRV_DIR/vision.env" <<'PY'
import sys
from urllib.parse import unquote, urlparse
for line in open(sys.argv[1], encoding="utf-8"):
    line = line.strip()
    if line.startswith("DATABASE_URL="):
        pw = urlparse(line.split("=", 1)[1].strip().strip("\"'")).password or ""
        print(unquote(pw), end="")
        break
PY
    )"
    if [ -n "$vision_pw" ] && [ "$vision_pw" != "CHANGE_ME" ]; then
        info "Setting cartei_vision role password from vision.env..."
        VISION_PW="$vision_pw" podman exec -i -e VISION_PW cartei-staging-postgres \
            psql -v ON_ERROR_STOP=1 -U cartei -d cartei <<'SQL'
\getenv pw VISION_PW
SELECT format('ALTER ROLE cartei_vision LOGIN PASSWORD %L', :'pw') \gexec
SQL
    fi
fi
wait_for "the app" app_up
podman exec cartei-staging-app uv run python manage.py seed_dev_data
info "Done."
