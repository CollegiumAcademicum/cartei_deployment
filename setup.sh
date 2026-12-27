#!/usr/bin/env bash
# Bootstrap script — run once on a fresh server to set up the full deployment.
# Prefer cloning and inspecting the repo before executing locally.
set -euo pipefail

REPO_URL="https://github.com/CollegiumAcademicum/cartei_deployment.git"
SRV_DIR="${CARTEI_DIR:-/tank/cartei}"
LINK_DIR="$HOME/cartei"
SERVICE_NAME="cartei"
SYSTEMD_DIR="/etc/systemd/system"

# ── helpers ────────────────────────────────────────────────────────────────
info() { echo "[setup] $*"; }
warn() { echo "[setup] WARNING: $*" >&2; }
die()  { echo "[setup] ERROR: $*" >&2; exit 1; }

main() {
    # ── 1. prerequisites ────────────────────────────────────────────────────
    info "Checking prerequisites..."
    command -v podman         >/dev/null 2>&1 || die "podman is not installed."
    command -v podman-compose >/dev/null 2>&1 \
      || podman compose version >/dev/null 2>&1 \
      || die "podman-compose is not installed."
    command -v git            >/dev/null 2>&1 || die "git is not installed."
    command -v systemctl      >/dev/null 2>&1 || warn "systemctl not found — skipping service setup."

    # ── 2. clone or update repo ─────────────────────────────────────────────
    if [ -d "$SRV_DIR/.git" ]; then
        info "Repo already exists at $SRV_DIR — pulling latest..."
        git -C "$SRV_DIR" pull --ff-only
    else
        info "Cloning repo to $SRV_DIR..."
        mkdir -p "$(dirname "$SRV_DIR")"
        git clone "$REPO_URL" "$SRV_DIR"
    fi

    if [ -L "$LINK_DIR" ]; then
        info "Symlink $LINK_DIR already exists — skipping."
    elif [ -d "$LINK_DIR" ]; then
        warn "$LINK_DIR is a real directory. Remove it and re-run if needed."
    else
        ln -s "$SRV_DIR" "$LINK_DIR"
        info "Created symlink: $LINK_DIR -> $SRV_DIR"
    fi

    cd "$SRV_DIR"

    # ── 3. .env ─────────────────────────────────────────────────────────────
    if [ ! -f .env ]; then
        install -m 600 .env.example .env
        info "Created .env (0600) from .env.example — fill in all CHANGE_ME values before starting."
    else
        chmod 600 .env
        info ".env already exists — ensured 0600 permissions."
    fi

    # ── 4. data directories ─────────────────────────────────────────────────
    info "Ensuring data directories exist..."
    mkdir -p data/postgres data/caddy

    # ── 5. systemd services ─────────────────────────────────────────────────
    if command -v systemctl >/dev/null 2>&1; then
        info "Installing systemd services..."
        cp "$SRV_DIR/$SERVICE_NAME.service"              "$SYSTEMD_DIR/$SERVICE_NAME.service"
        cp "$SRV_DIR/$SERVICE_NAME-update.service"       "$SYSTEMD_DIR/$SERVICE_NAME-update.service"
        cp "$SRV_DIR/$SERVICE_NAME-update.timer"         "$SYSTEMD_DIR/$SERVICE_NAME-update.timer"

        systemctl daemon-reload
        systemctl enable "$SERVICE_NAME.service"
        systemctl enable --now "$SERVICE_NAME-update.timer"
        # Email drift check was removed (FreeIPA is the email SSOT, CArtei#70) — retire it.
        systemctl disable --now "$SERVICE_NAME-drift-check.timer" 2>/dev/null || true
        rm -f "$SYSTEMD_DIR/$SERVICE_NAME-drift-check.service" "$SYSTEMD_DIR/$SERVICE_NAME-drift-check.timer"
        systemctl daemon-reload
        info "Services enabled."
    else
        warn "Skipped systemd setup — run manually if needed."
    fi

    # ── done ────────────────────────────────────────────────────────────────
    echo ""
    echo "Setup complete. Next steps:"
    echo ""
    echo "  1. Edit .env and fill in all CHANGE_ME values:"
    echo "       nano $SRV_DIR/.env"
    echo ""
    echo "  2. Pull images and start:"
    echo "       cd $SRV_DIR && podman compose pull && systemctl start $SERVICE_NAME.service"
    echo ""
    echo "  After that, the service auto-starts at every boot."
    echo ""
    echo "  For tenant-account provisioning, create the 'CArtei User Provisioner' IPA role"
    echo "  and the cartei_user_management user, then set the IPA_* values in .env (see identity.md)."
}

main "$@"
