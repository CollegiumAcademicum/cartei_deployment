#!/usr/bin/env bash
# Set up CArtei staging next to prod on the cartei VM. Safe to run again.
#   curl -fsSL https://raw.githubusercontent.com/CollegiumAcademicum/cartei_deployment/main/setup-staging.sh | sudo bash
set -euo pipefail

REPO_URL="https://github.com/CollegiumAcademicum/cartei_deployment.git"
SRV_DIR="${CARTEI_STAGING_DIR:-/tank/cartei-staging}"
SYSTEMD_DIR="/etc/systemd/system"

info() { echo "[setup-staging] $*"; }
die()  { echo "[setup-staging] ERROR: $*" >&2; exit 1; }

command -v podman    >/dev/null 2>&1 || die "podman is not installed."
command -v git       >/dev/null 2>&1 || die "git is not installed."
command -v systemctl >/dev/null 2>&1 || die "systemctl not found."

if [ -d "$SRV_DIR/.git" ]; then
    info "Repo already exists at $SRV_DIR — pulling latest..."
    git -C "$SRV_DIR" pull --ff-only
else
    info "Cloning repo to $SRV_DIR..."
    git clone "$REPO_URL" "$SRV_DIR"
fi
cd "$SRV_DIR/staging"

if [ -f .env ]; then
    chmod 600 .env
    info ".env already exists — skipping."
else
    install -m 600 .env.example .env
    info "Created .env — fill in all CHANGE_ME values before starting."
fi
if [ -f vision.env ]; then
    chmod 600 vision.env
    info "vision.env already exists — skipping."
else
    install -m 600 vision.env.example vision.env
    info "Created vision.env — set the cartei_vision password before running cartei-staging-vision."
fi
mkdir -p data/postgres

info "Installing systemd units..."
cp cartei-staging.service cartei-staging-update.service cartei-staging-update.timer \
   cartei-staging-vision.timer "$SYSTEMD_DIR/"
mkdir -p /etc/containers/systemd
cp cartei-staging-vision.container /etc/containers/systemd/cartei-staging-vision.container
systemctl daemon-reload
systemctl enable cartei-staging.service

cat <<EOF

Setup complete. Next steps (operations.md, Staging):

  1. sudo nano $SRV_DIR/staging/.env
  2. sudo nano $SRV_DIR/staging/vision.env
  3. cd $SRV_DIR/staging && sudo podman compose pull && sudo bash reset.sh
  4. sudo systemctl enable --now cartei-staging-update.timer cartei-staging-vision.timer
EOF
