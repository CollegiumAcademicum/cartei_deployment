#!/usr/bin/env bash
# Pull the :test images and restart staging if one of them is new. Run every
# 2 minutes by cartei-staging-update.timer; silent when there is nothing to do.
set -euo pipefail

# Do not resurrect staging if an operator intentionally stopped it.
systemctl is-active --quiet cartei-staging.service || exit 0

REGISTRY="ghcr.io/collegiumacademicum"
changed=""

for pair in "cartei-staging-migrate cartei-db" "cartei-staging-app cartei-web"; do
    read -r container name <<< "$pair"
    image="$REGISTRY/$name:test"
    # <3>/<5>: journal priorities error/notice; the unit drops everything below notice.
    if ! error="$(podman pull --quiet "$image" 2>&1 >/dev/null)"; then
        echo "<3>[staging-update] pull of $image failed, staging keeps running as it is: $(echo "$error" | tail -n 1)"
        exit 1
    fi
    running="$(podman container inspect --format '{{.Image}}' "$container" 2>/dev/null || true)"
    if [ "$running" != "$(podman image inspect --format '{{.Id}}' "$image")" ]; then
        changed="$changed $name"
    fi
done

[ -n "$changed" ] || exit 0
echo "<5>[staging-update] new image:$changed, restarting staging"
systemctl restart cartei-staging.service
podman image prune -f >/dev/null
