#!/usr/bin/env bash
# CArtei database backup — dump, encrypt (age), upload to Cloudflare R2.
# Runs on the DB VM, invoked by cartei-backup.service. Manual run:
#   sudo /tank/cartei/backup.sh
# Config comes from the environment; the systemd unit loads it via EnvironmentFile,
# and for manual runs we load ENV_FILE here too (preferring a dedicated backup.env
# if present so backups don't need full app secrets).
set -euo pipefail
umask 077

if [ -z "${ENV_FILE:-}" ]; then
    if [ -f /tank/cartei/backup.env ]; then
        ENV_FILE=/tank/cartei/backup.env
    else
        ENV_FILE=/tank/cartei/.env
    fi
fi
if [ -f "$ENV_FILE" ]; then
    while IFS='=' read -r k v || [ -n "$k" ]; do
        k="${k#"${k%%[![:space:]]*}"}"
        case "$k" in ''|'#'*) continue ;; esac
        [[ "$k" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
        # Strip matching single/double quotes (aligning manual runs with systemd EnvironmentFile=).
        if [[ "$v" =~ ^\"(.*)\"$ || "$v" =~ ^\'(.*)\'$ ]]; then
            v="${BASH_REMATCH[1]}"
        fi
        [ -n "${!k:-}" ] || export "$k=$v"   # don't override vars already in the env
    done < "$ENV_FILE"
fi

BACKUP_DIR="${BACKUP_DIR:-/var/backup/cartei}"
PG_CONTAINER="${PG_CONTAINER:-cartei_postgres_1}"
POSTGRES_USER="${POSTGRES_USER:-cartei}"
POSTGRES_DB="${POSTGRES_DB:-cartei}"
RETENTION_DAYS="${BACKUP_RETENTION_DAYS:-90}"
AGE_RECIPIENT="${AGE_RECIPIENT:-}"   # age public key; required
R2_REMOTE="${R2_REMOTE:-}"           # rclone remote+bucket, e.g. r2:cartei-db-backup; empty = local only

info() { echo "[backup] $*"; }
warn() { echo "[backup] WARNING: $*" >&2; }
die()  { echo "[backup] ERROR: $*" >&2; exit 1; }

partial=""
cleanup() {
    [ -n "$partial" ] && rm -f "$partial"
}
trap cleanup EXIT

command -v podman >/dev/null 2>&1 || die "podman not found"
mkdir -p "$BACKUP_DIR"
chmod 700 "$BACKUP_DIR"
stamp="$(date +%Y-%m-%d_%H%M%S)"

# ── dump + encrypt ────────────────────────────────────────────────────────────
# Encryption is mandatory: refuse to run rather than write a plaintext dump.
[ -n "$AGE_RECIPIENT" ] || die "AGE_RECIPIENT is not set — refusing to write an unencrypted backup."
command -v age >/dev/null 2>&1 || die "age not found (required for encryption)"

# set -o pipefail makes a pg_dump failure abort the whole pipe — without it a
# failed dump would still write a valid-looking (empty) gzip and "succeed".
# Write to .partial then atomic mv, so a crash never leaves a truncated backup.
out="$BACKUP_DIR/$stamp.sql.gz.age"
partial="$out.partial"
info "Dumping + encrypting → $out"
# --exclude-table-data drops each table's rows but keeps its schema. The document
# tables store the uploaded file bytes in a NOT NULL file_data column, so a
# metadata-only row can't be restored anyway — exclude the whole table's data,
# same as enrollment_proof. Structure (and every other table) is still dumped.
# NOTE: confidentiality_clearance_event has a FK to vertraulichkeitserklaerung_document;
# restoring requires handling that FK until document blobs are included in backups.
podman exec "$PG_CONTAINER" pg_dump -U "$POSTGRES_USER" "$POSTGRES_DB" \
    --exclude-table-data=enrollment_proof \
    --exclude-table-data=datenschutz_document \
    --exclude-table-data=photoerlaubnis_document \
    --exclude-table-data=vertraulichkeitserklaerung_document \
    --exclude-table-data=mietvertrag_document \
    --exclude-table-data=mietbedingungen_document \
    | gzip | age -r "$AGE_RECIPIENT" > "$partial"
mv "$partial" "$out"
partial=""
info "Wrote $(du -h "$out" | cut -f1) $out"

# ── upload to R2 ──────────────────────────────────────────────────────────────
if [ -n "$R2_REMOTE" ]; then
    command -v rclone >/dev/null 2>&1 || die "rclone not found but R2_REMOTE is set"
    info "Uploading → $R2_REMOTE/$(basename "$out")"
    # --no-check-dest: filenames are unique timestamps, so never stat the remote
    # object first (that HeadObject would 403 a write-only token). One PutObject.
    rclone copyto --no-check-dest "$out" "$R2_REMOTE/$(basename "$out")"
    info "Uploaded."
else
    warn "R2_REMOTE unset — keeping local copy only."
fi

# ── prune local (R2 retention is a bucket lifecycle rule, see operations.md) ──
find "$BACKUP_DIR" -maxdepth 1 -name '*.sql.gz*' -mtime "+$RETENTION_DAYS" -delete
info "Pruned local backups older than $RETENTION_DAYS days."
