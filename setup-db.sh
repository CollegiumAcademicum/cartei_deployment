#!/usr/bin/env bash
# Bootstrap script for the cartei VM — run once on a fresh server.
# Prefer cloning and inspecting the repo before executing locally.
set -euo pipefail

REPO_URL="https://github.com/CollegiumAcademicum/cartei_deployment.git"
SRV_DIR="${CARTEI_DIR:-/tank/cartei}"
LINK_DIR="$HOME/cartei"
SERVICE_NAME="cartei-db"
SYSTEMD_DIR="/etc/systemd/system"

# ── helpers ────────────────────────────────────────────────────────────────
info() { echo "[setup-db] $*"; }
warn() { echo "[setup-db] WARNING: $*" >&2; }
die()  { echo "[setup-db] ERROR: $*" >&2; exit 1; }

main() {
    # ── 1. prerequisites ────────────────────────────────────────────────────
    info "Checking prerequisites..."
    command -v podman         >/dev/null 2>&1 || die "podman is not installed."
    command -v podman-compose >/dev/null 2>&1 \
      || podman compose version >/dev/null 2>&1 \
      || die "podman-compose is not installed."
    command -v git            >/dev/null 2>&1 || die "git is not installed."
    command -v systemctl      >/dev/null 2>&1 || warn "systemctl not found — skipping service setup."
    command -v age            >/dev/null 2>&1 || warn "age not installed — needed for encrypted backups (AGE_RECIPIENT)."
    command -v rclone         >/dev/null 2>&1 || warn "rclone not installed — needed for R2 upload (R2_REMOTE)."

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

    # ── 3. .env & vision.env (strictly 0600) ────────────────────────────────
    if [ ! -f .env ]; then
        install -m 600 .env.example .env
        info "Created .env (0600) from .env.example — fill in POSTGRES_* and DATABASE_URL before starting."
    else
        chmod 600 .env
        info ".env already exists — ensured 0600 permissions."
    fi

    # cartei_vision worker connects with its own least-privilege DB role over cartei_default.
    if [ ! -f vision.env ]; then
        install -m 600 vision.env.example vision.env
        info "Created vision.env (0600) from vision.env.example — set the cartei_vision role password before the nightly run."
    else
        chmod 600 vision.env
        info "vision.env already exists — ensured 0600 permissions."
    fi

    # ── 4. data directories ─────────────────────────────────────────────────
    info "Ensuring data directories exist..."
    mkdir -p data/postgres

    # ── 5. SELinux contexts ─────────────────────────────────────────────────
    # The deploy dir (/tank) is not labelled for systemd (init_t) to
    # read/exec — cartei-backup.service reads .env and execs backup.sh directly.
    # On the production VM /tank/cartei is a virtiofs share mounted with a fixed
    # context=container_file_t (see operations.md, "Storage"); there these labels
    # don't apply and are not needed: the backup unit runs backup.sh via bash.
    if command -v semanage >/dev/null 2>&1 && command -v restorecon >/dev/null 2>&1; then
        info "Applying SELinux file contexts..."
        semanage fcontext -a -t etc_t "$SRV_DIR/\.env"        2>/dev/null || true
        semanage fcontext -a -t etc_t "$SRV_DIR/backup\.env"  2>/dev/null || true
        semanage fcontext -a -t etc_t "$SRV_DIR/vision\.env"  2>/dev/null || true
        semanage fcontext -a -t etc_t "$SRV_DIR/rclone\.conf" 2>/dev/null || true
        semanage fcontext -a -t bin_t "$SRV_DIR/.*\.sh"       2>/dev/null || true
        restorecon -Rv "$SRV_DIR" >/dev/null || true
    else
        command -v getenforce >/dev/null 2>&1 && [ "$(getenforce)" = "Enforcing" ] \
            && warn "SELinux is Enforcing but semanage/restorecon missing — install policycoreutils-python-utils, else the backup service can't read .env."
    fi

    # ── 6. systemd services ─────────────────────────────────────────────────
    if command -v systemctl >/dev/null 2>&1; then
        info "Installing systemd services..."
        cp "$SRV_DIR/$SERVICE_NAME.service"         "$SYSTEMD_DIR/$SERVICE_NAME.service"
        cp "$SRV_DIR/cartei-backup.service"         "$SYSTEMD_DIR/cartei-backup.service"
        cp "$SRV_DIR/cartei-backup.timer"           "$SYSTEMD_DIR/cartei-backup.timer"
        cp "$SRV_DIR/cartei-vision.timer"           "$SYSTEMD_DIR/cartei-vision.timer"
        # Quadlet: systemd generates cartei-vision.service from this .container file.
        mkdir -p /etc/containers/systemd
        cp "$SRV_DIR/cartei-vision.container"       /etc/containers/systemd/cartei-vision.container

        systemctl daemon-reload
        systemctl enable "$SERVICE_NAME.service"
        systemctl enable --now cartei-backup.timer
        systemctl enable --now cartei-vision.timer
        info "Services enabled."
    else
        warn "Skipped systemd setup — run manually if needed."
    fi

    # ── done ────────────────────────────────────────────────────────────────
    echo ""
    echo "Setup complete. Next steps:"
    echo ""
    echo "  1. Edit .env — only POSTGRES_DB, POSTGRES_USER, POSTGRES_PASSWORD are needed:"
    echo "       nano $SRV_DIR/.env"
    echo ""
    echo "  2. Pull image and start:"
    echo "       cd $SRV_DIR && podman compose -f docker-compose.db.yaml pull && systemctl start $SERVICE_NAME.service"
    echo ""
    echo "  After that, the service auto-starts at every boot."
    echo ""
}

main "$@"
