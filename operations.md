# CArtei — Operations

Runbook for deploying and running CArtei. Runtime is **Podman + systemd** on
one dedicated VM, **cartei** (`cartei.intranet.ca-hd.de`, `10.10.1.131`; moved from pod0 on 2026-11-25). SSH + sudo: FreeIPA `admins` and `cartei_sysadmins` (HBAC `allow_cartei_sysadmins`, sudo rule `cartei_sysadmins_sudo`) plus local `core`. sshd enforces the same set via `AllowGroups admins cartei_sysadmins core` in `/etc/ssh/sshd_config.d/01-hardening.conf` (not in this repo). The CArtei app group `cartei_admin` is nested in `cartei_sysadmins`, so CArtei admins get SSH + sudo; extra shell-only admins go directly into `cartei_sysadmins`. All commands assume the deploy dir `/tank/cartei` (symlinked `~/cartei`).

Login, FreeIPA groups, the `cartei_user_management` service account, clearance
grant and impersonation: [`identity.md`](identity.md).

- [Architecture](#architecture) · [Storage](#storage) · [Initial setup](#initial-setup) · [Day-to-day](#day-to-day) · [Logs](#logs)
- [Staging](#staging) · [Feature switches](#feature-switches) · [Updates](#updates) · [DB migrations](#db-migrations) · [DB access from a workstation](#db-access-from-a-workstation) · [Backups](#backups)
- [cartei_vision](#cartei_vision-enrollment-proof-auto-verification)

## Architecture

| systemd unit | Runs | Compose file |
|--------------|------|--------------|
| `cartei-db.service` | PostgreSQL 16 | `docker-compose.db.yaml` |
| `cartei.service` | `migrate` container (Alembic), then `app` (Django + gunicorn), then `caddy` (TLS) | `docker-compose.yaml` |

`cartei.service` requires `cartei-db.service`. Both compose projects share the
`cartei_default` network (created by the DB compose); the app reaches Postgres
as `cartei_postgres_1:5432`. Postgres publishes 5432 on `127.0.0.1` only (for
`cartei-vision`, `Network=host`). The app publishes 8000 on `127.0.0.1` only.
TLS terminates at the VM's own **Caddy** (`caddy` service, `Caddyfile` in this
repo, certs in `data/caddy`), which runs on the **host network** and proxies to
`127.0.0.1:8000`. Host networking is deliberate: ports published by Podman are
DNAT'd by netavark's own nftables rules and bypass the VM's firewalld zone
(`cartei-internal`: 22/80/443 only from 10.1.0.0/16 and 10.10.0.0/16), while
Caddy's own sockets are filtered by it. The cert comes from Let's Encrypt via
HTTP-01 through the ingress.

The `app` container depends on `migrate`: on every start, `migrate` runs the
`cartei_db` Alembic migrations to `head`, then `app` boots. App images come
from `ghcr.io/collegiumacademicum/` (`cartei-web`, `cartei-db`); Postgres is
stock `docker.io/postgres:16`.

### Client IPs are not visible to the app

Inbound HTTPS is routed by the org **ingress VM** (`10.10.0.12`) using nginx
`stream` + `ssl_preread` — a layer-4 SNI passthrough that never decrypts TLS and
opens a fresh TCP connection to the backend. So it cannot set `X-Forwarded-For`,
and every downstream (including the Caddy on the cartei VM where TLS
terminates) sees the source IP as the ingress, `10.10.0.12`. That is why the
admin session list shows `10.10.0.12` for every session — the real client IP is
lost at the ingress and no app behind it can recover it.

This is cosmetic only (the IP is never used for auth). Recovering real client
IPs needs the **PROXY protocol** on the shared ingress, enabled host by host
(ca_intranet#34). Then cartei's Caddy logs the real IP in its own access log;
the app still doesn't log IPs. Until then, use **User-Agent** (which does
pass through, decrypted at Caddy) plus login time to tell sessions
apart.

Images are pushed by each repo's `docker.yaml` workflow using the built-in
`GITHUB_TOKEN` (no Docker Hub secrets). If the GHCR packages are **private**,
the VMs must authenticate before pulling — once per VM:
```bash
echo "$GHCR_PAT" | podman login ghcr.io -u <github-user> --password-stdin
```
(`$GHCR_PAT` = a classic PAT with `read:packages`). Making the packages public
in the org's package settings removes this step.

## Storage

Since 2026-12-22 `/tank/cartei` (the whole deploy dir: compose files, `.env`,
`data/postgres`, `data/caddy`, `certs`) is **not on the VM disk** but a virtiofs
share from the Proxmox host: ZFS dataset `tank/encrypted/vms/cartei` (encrypted,
aes-256-gcm, replicated with syncoid to the backup NUC), dir mapping `cartei_mount`,
attached to VM 131 as `virtiofs0`. Before that it was a plain directory on the VM
disk (pve0 `rpool`).

In the VM:
- `/etc/systemd/system/tank-cartei.mount` mounts it at `/tank/cartei` with
  `Options=context="system_u:object_r:container_file_t:s0"`. SELinux is enforcing,
  and the share has no per-file labels, so every file gets this one label. Containers
  can use it (the `:z` volume flags are then no-ops), and systemd reads `.env` fine.
- Drop-in `10-tank-cartei.conf` with `RequiresMountsFor=/tank/cartei` for
  `cartei`, `cartei-db`, `cartei-backup`, `cartei-update` and `cartei-vision`, so
  nothing starts on an empty directory if the share is missing.
- Use **one flat dataset**, no child datasets: children show up in the guest as
  separate virtiofs submounts without the `context=` label (`unlabeled_t`), and
  containers get "Permission denied".
- Scripts on the share can't be exec'd by systemd directly (they can't be `bin_t`).
  Run them via an interpreter, as `cartei-backup.service` does (`bash backup.sh`).

After a reboot of the Proxmox host, `tank/encrypted` must be unlocked by hand.
Until then the share is missing and CArtei stays down (by design, via
`RequiresMountsFor`). Afterwards: `sudo systemctl start tank-cartei.mount
cartei-db.service cartei.service`, or reboot the VM.

## Initial setup

Both scripts are idempotent, clone/update the repo into `/tank/cartei`, and are
run on the same VM — DB first:
```bash
curl -fsSL https://raw.githubusercontent.com/CollegiumAcademicum/cartei_deployment/main/setup-db.sh | bash
curl -fsSL https://raw.githubusercontent.com/CollegiumAcademicum/cartei_deployment/main/setup.sh | bash
nano /tank/cartei/.env          # fill every CHANGE_ME
podman compose -f docker-compose.db.yaml pull && systemctl start cartei-db.service
podman compose pull && systemctl start cartei.service
```
The host name in `Caddyfile` must match `ALLOWED_HOSTS`, and the ingress must route
it (ports 443 and 80) to this VM before `cartei.service` first starts, so Caddy's
first certificate request succeeds.

`setup-db.sh` installs the backup + vision timers, `setup.sh` the update timer.

## Day-to-day

```bash
systemctl status cartei.service        # or cartei-db.service
bash ~/cartei/start.sh                  # pull app images + start the app
bash ~/cartei/stop.sh                   # stop the app
bash ~/cartei/start-db.sh               # start Postgres, wait until ready, run cartei_vision once
bash ~/cartei/stop-db.sh                # stop Postgres (stop the app first)
sudo podman logs -f cartei_app_1       # app logs (containers are root's: use sudo)
sudo podman logs -f cartei_postgres_1
```

## Logs

Every container logs to **journald** on the VM (`logging: driver: journald` in the
compose files). The journal is persistent with a **size cap only**
(`SystemMaxUse=900M`, ca_intranet `deploy/cartei/90-cartei-journald.conf`): the
local copy is a buffer. The long-term store is **Loki on the monitoring VM**, fed
by Alloy from the journal (ca_intranet#33, #35), with no size or time limit for
now. Until Loki runs, the VM journal is the only copy.

Keep the journal for real events: health checks run every 60 s (each run is a
line), gunicorn skips `/version`, and the Podman API that Beszel polls logs
warnings only (ca_intranet `deploy/cartei/podman-api-quiet.conf`). Before that,
200M held about two days (the cap is 900M since 2026-12-23). `journalctl --disk-usage` and the oldest entry tell how
far back it reaches.

Lines are **logfmt** (CArtei#249); journald adds the timestamp:

| Logger | Example | Meaning |
|--------|---------|---------|
| `gunicorn.access` | `event=request method=GET path="/tenants/12/" status=200 bytes=5120 ms=41 ua="…"` | one line per request: path without query string, no client IP, health checks on `/version` skipped |
| `app.access` | `event=file_access user=ada kind=document type=sepa_lastschriftmandat tenant=12 doc=40` | who opened which file (CArtei#253); `as=` while impersonating; ids only, never file names |
| `app.security` | `event=permission_denied user=ada method=GET path=/admin/permissions/` | every 403 |
| `app.auth` | `event=groups_changed user=ada added=cartei_werkstatt removed=-` | rights gained/lost at the group sync |
| `app.*`, `django` | `level=ERROR logger=…` | errors, provisioning, LDAP |

Logins, sessions, impersonation, clearance and AG membership changes are in the
append-only DB tables (`user_session`, `impersonation_event`, …), not in the log.

```bash
sudo journalctl CONTAINER_NAME=cartei_app_1 --since -24h | grep ' logger=app\.'       # app lines only
sudo journalctl CONTAINER_NAME=cartei_app_1 | grep 'event=file_access .*tenant=12 '    # who opened tenant 12's files
sudo journalctl CONTAINER_NAME=cartei_app_1 --since today | grep event=permission_denied
sudo journalctl --disk-usage                                                         # cap: 900M
sudo journalctl -u cartei-vision.service --no-pager | tail                           # nightly vision run
```

## Staging

`https://cartei-staging.ca-hd.de` runs the `test` branches of CArtei and cartei_db
with made-up data, on the same VM as prod. How a change gets from `test` to prod:
[conventions §12](https://github.com/CollegiumAcademicum/cartei_project/blob/main/docs/conventions.md#12-git-and-pull-requests).

| | Prod | Staging |
|---|---|---|
| Directory | `/tank/cartei` | `/tank/cartei-staging/staging` (VM disk, own clone of this repo) |
| Images | `:latest` | `:test` |
| Units | `cartei-db`, `cartei` | `cartei-staging` (Postgres, migrate, app) |
| App port | `127.0.0.1:8000` | `127.0.0.1:8001` |
| Updated | 04:00 | when a new image exists, checked every 2 minutes |
| Backup | yes | no |
| Vision | yes (`cartei-vision.service`, 04:30) | yes (`cartei-staging-vision.service`, 04:45, `:latest`) |

Prod's Caddy serves both host names. With `CARTEI_ENV=staging` the app shows the
staging banner and allows `manage.py seed_dev_data`, and otherwise behaves like prod:
outgoing mail uses `EMAIL_FROM_NAME="CArtei- STAGING"`, and FreeIPA writes use the
dedicated `cartei_staging_user_management` account (same `CArtei User Provisioner`
role and `ag.*`/`in.*` member-manager grants as prod, **not** member manager of
`confidentiality_clearance` — so the clearance grant dialogue and passkey step-up
run like prod, while FreeIPA itself blocks the clearance write). See
[`identity.md`](identity.md).

### Set up staging (once)

1. **DNS:** nothing to do, `*.ca-hd.de` points to the ingress.
2. **Ingress:** the name is routed to this VM for ports 443 and 80, with PROXY protocol
   (done 2026-12-27 with `ingress-edit`, ca_intranet `deploy/ca-ingress`).
3. **Keycloak:** clients `cartei-staging` and `cartei-staging-stepup`, see [`identity.md`](identity.md#login-keycloak).
4. **FreeIPA:** dedicated `cartei_staging_user_management` service account, see [`identity.md`](identity.md#ldap-account-provisioning).
5. On the VM:
   ```bash
   curl -fsSL https://raw.githubusercontent.com/CollegiumAcademicum/cartei_deployment/main/setup-staging.sh | sudo bash
   sudo nano /tank/cartei-staging/staging/.env          # fill every CHANGE_ME, with new secrets
   sudo nano /tank/cartei-staging/staging/vision.env    # set a staging password for cartei_vision
   cd /tank/cartei-staging/staging
   sudo podman compose pull && sudo bash reset.sh       # start, migrate, set vision pw, seed
   sudo systemctl enable --now cartei-staging-update.timer cartei-staging-vision.timer
   ```
6. Let prod's Caddy serve the new name (no interruption). The live
   `Caddyfile` was edited on the VM on 2026-12-25; the repo now has the same settings,
   so the first `diff` may only show the staging block:
   ```bash
   cd /tank/cartei && sudo git fetch
   sudo git show origin/main:Caddyfile | diff Caddyfile -
   sudo git checkout Caddyfile && sudo git pull --ff-only
   sudo podman exec -i cartei_caddy_1 sh -c 'cat > /tmp/Caddyfile && caddy reload --config /tmp/Caddyfile --adapter caddyfile' < Caddyfile
   ```
   Not `podman restart cartei_caddy_1`: it refuses, because the finished `migrate`
   container counts as a dependency that isn't running. The pipe is needed because
   `git` replaces the file and the container keeps seeing the old one until
   `cartei.service` restarts.

### Change the staging files

The clone in `/tank/cartei-staging` is not updated automatically. After a change to
`staging/` in this repo, run `setup-staging.sh` again (it pulls and reinstalls the units,
`.env` stays), then `sudo systemctl restart cartei-staging.service`.

### Use staging

```bash
sudo bash /tank/cartei-staging/staging/reset.sh          # wipe the staging DB and seed it again
sudo systemctl start cartei-staging-update.service       # check for a new image now
sudo systemctl start cartei-staging-vision.service       # run enrollment-proof verification on staging
sudo journalctl -u cartei-staging-update.service -n 20   # updates and failed pulls
sudo journalctl -u cartei-staging-vision.service -n 20   # staging vision runs
sudo podman logs -f cartei-staging-app
sudo systemctl stop cartei-staging-update.timer cartei-staging.service   # stop; the timer first, or it starts staging again
```

Reset staging when a migration on `test` was changed or dropped: the database then
knows a revision that no longer exists and `cartei-staging-migrate` fails.

## Feature switches

Prod shows only the parts listed in `CARTEI_FEATURES` in `/tank/cartei/.env`. The rest
is 404 for everyone, admins included, and linked nowhere. No data is deleted.

| Switch | Part | Also needs |
|---|---|---|
| `ag_selfservice` | "Meine AGs": join and leave AGs | |
| `ag_overview` | AG overview | |
| `profile_setup` | required form at the first login | |
| `rooms` | WGs and rooms | |
| `tenants` | Bewohnende, profiles, accounts, Briefkasten | `rooms` |
| `documents` | documents, generated documents, clearance grant | `tenants` |
| `enrollment_proofs` | Ausbildungsnachweise | `tenants` |
| `notes` | internal notes | `tenants` |
| `damages` | damages | `rooms` |
| `deposit` | Kaution and tariffs | `tenants`, `damages` |
| `handover` | Übergabe | `tenants`, `rooms`, `damages` |
| `abfragen` | Engagement-Abfragen, AG-Status | |
| `statistics` | figures on the dashboard and the admin portal | |
| `gmbh` | Geschäftsführung | |

To see on staging what prod will look like, set prod's value in
`/tank/cartei-staging/staging/.env` (normally `all`) and restart `cartei-staging.service`.

Launch a part: try it on staging, then add its name in prod and restart:
```bash
sudo nano /tank/cartei/.env          # CARTEI_FEATURES=ag_selfservice,ag_overview,…
sudo systemctl restart cartei.service
```
With a typo or a missing dependency the app does not start and says why:
`sudo podman logs cartei_app_1`.

## Updates

App images are pulled and the service restarted **nightly at 04:00** via
`cartei-update.timer` (`pull` → `restart cartei.service`, which re-runs
migrations) — after the 03:30 backup so a bad update can be restored. Manual:
```bash
podman compose pull && systemctl restart cartei.service
```
Postgres has no update timer — it is pinned to `16`; update it
deliberately with `podman compose -f docker-compose.db.yaml pull && systemctl restart cartei-db.service`.

## DB migrations

Migrations live in the **`cartei_db`** repo and run automatically via the
`migrate` container on every app start/restart. To apply manually (e.g. during
development against a running DB):
```bash
cd cartei_db
DATABASE_URL=... uv run alembic upgrade head
```

## DB access from a workstation

Postgres is only on `127.0.0.1:5432`, so external clients (PyCharm/DataGrip,
psql) go through an SSH tunnel. The VM's `sshd_config.d/01-hardening.conf` sets
`AllowTcpForwarding no` globally; a `Match` block at the **end** of
`/etc/ssh/sshd_config` (added 2026-12-02, not in this repo) re-allows it for
admins, to the DB port only:
```
Match Group admins
    AllowTcpForwarding local
    PermitOpen 127.0.0.1:5432
```
Keep it at the end of the main file: a `Match` block runs until the next `Match`
or EOF, so in an early drop-in it would swallow the global settings after it.
Verify with `sudo sshd -T -C user=<uid>,host=x,addr=10.10.0.1 | grep -iE
"allowtcpforwarding|permitopen"` (admin: `local` / `127.0.0.1:5432`; anyone
else: `no`).

Client side: SSH tunnel to `cartei.intranet.ca-hd.de`, DB host **`127.0.0.1`**
(not `localhost`; may resolve to `::1`), port 5432, db `cartei`. Or by hand:
`ssh -N -L 15432:127.0.0.1:5432 cartei.intranet.ca-hd.de`. The `cartei` role
owns everything — mark the data source read-only or use a read-only role.

## Backups

Runs on the **cartei VM**. `cartei-backup.timer` fires `backup.sh` **daily at 03:30**
(`cartei-backup.service`, config loaded from `.env`). Each run:

```
pg_dump → gzip → age -r $AGE_RECIPIENT → /var/backup/cartei/<ts>.sql.gz.age → rclone → R2
```

- Encrypted with **age** (asymmetric): the VM holds only the *public* key, so a
  compromised server or R2 bucket cannot decrypt any backup. Only the offline
  private key can. Encryption is **mandatory** — if `AGE_RECIPIENT` is unset the
  backup aborts rather than writing plaintext.
- Local retention: `BACKUP_RETENTION_DAYS` (default 90). Remote retention: an R2
  **bucket lifecycle rule** (below) — the script does not prune R2.

Manual backup: `sudo bash /tank/cartei/backup.sh`

Self-check (age round-trip + prune logic, no DB/R2): `./test-backup.sh`

### Backup size

Uploaded files live **in Postgres** (`bytea`): document/proof PDFs in `file_data`,
damage photos in `photo_data`. So the DB, and every daily dump × 90 days of
retention, grows with uploads. That is deliberate (one consistent backup, no
separate file store), but check the trend now and then:

```sql
SELECT relname, pg_size_pretty(pg_total_relation_size(relid)) AS size
FROM pg_stat_user_tables ORDER BY pg_total_relation_size(relid) DESC LIMIT 10;
SELECT pg_size_pretty(pg_database_size('cartei'));
```
```bash
ls -lh /var/backup/cartei | tail -5   # dump size per day
du -sh /var/backup/cartei              # local retention total
```

The CArtei mirror models defer the file columns (`DeferBlobManager`), so list
views never load them; only the download views read the bytes. In DB clients,
name your columns instead of `SELECT *` on these tables.

### One-time setup

**1. Encryption key** — generate the keypair **on your workstation, not the server**:
```bash
age-keygen -o cartei-backup-key.txt          # store this file in a password manager
```
Copy the `# public key: age1...` value into `AGE_RECIPIENT` in `/tank/cartei/.env`
on the VM. The private key file never touches the server.

**2. Cloudflare R2** — create a bucket and a bucket-scoped R2 API token
(prefer write-only or enable R2 Bucket Lock / Object Retention so a compromised
VM cannot delete historical backups), then configure the rclone remote on the VM.
Either copy the template:
```bash
install -m 600 /tank/cartei/rclone.conf.example /tank/cartei/rclone.conf   # fill in token + endpoint
```
or run it interactively (`RCLONE_CONFIG=/tank/cartei/rclone.conf rclone config` →
name `r2`, storage `s3`, provider `Cloudflare`, endpoint
`https://<ACCOUNT_ID>.r2.cloudflarestorage.com`, region `auto`).

Set `R2_REMOTE=r2:<bucket>` and `RCLONE_CONFIG=/tank/cartei/rclone.conf` in `.env`
(the `r2` prefix must match the remote name in `rclone.conf`).

**3. Remote retention** — in the R2 dashboard add a lifecycle rule to expire objects
after N days (matches local retention; keeps R2 from growing forever).

**SELinux (CentOS/RHEL):** `setup-db.sh` relabels the deploy dir so systemd can read
`.env` (`etc_t`) and exec `backup.sh` (`bin_t`) — files under `/tank/cartei`
default to `var_t`, which `init_t` won't read/exec directly. After a `git pull`
that adds files, re-run
`sudo restorecon -Rv /tank/cartei` (or `sudo bash setup-db.sh`).

Verify after the first run:
```bash
ls -lh /var/backup/cartei/
sudo journalctl -u cartei-backup.service --no-pager | tail
rclone ls r2:cartei-db-backup
```

### Restore

Fetch the dump (from R2 or local), then decrypt with the **offline private key** and
pipe into psql:
```bash
rclone copyto r2:cartei-db-backup/2026-08-09_033000.sql.gz.age ./restore.sql.gz.age   # or use a local file
age -d -i cartei-backup-key.txt restore.sql.gz.age | gunzip \
  | podman exec -i cartei_postgres_1 psql -v ON_ERROR_STOP=1 -U cartei cartei
```

## cartei_vision (enrollment-proof auto-verification)

Runs on the **cartei VM** as a nightly one-shot Podman Quadlet, installed by
`setup-db.sh` (`cartei-vision.container` → generated `cartei-vision.service`,
fired by `cartei-vision.timer` at 04:30). Image:
`ghcr.io/collegiumacademicum/cartei-vision:latest` (built from `cartei_vision` +
`cartei_db` by that repo's `docker.yaml` workflow). The quadlet sets
`Pull=newer`, so each nightly run pulls a fresh image itself — the VM needs
no update timer. Trust anchors are baked into the image; no host trust dir is
needed.

One-time setup — set the least-privilege role's password interactively (avoids
exposing the password in command-line arguments or shell history):
```bash
# grant/revoke SQL lives in cartei_db (least-priv role for cartei_vision)
podman exec -it cartei_postgres_1 psql -U cartei cartei
# at the psql prompt:
\password cartei_vision
\q
nano /tank/cartei/vision.env      # DATABASE_URL=...@cartei_postgres_1:5432/cartei
```

Run manually / check:
```bash
sudo systemctl start cartei-vision.service
sudo journalctl -u cartei-vision.service --no-pager | tail
systemctl list-timers cartei-vision.timer
```
