# cartei_deployment

Deployment of **CArtei** (the tenant management system of Collegium Academicum)
on one dedicated VM, `cartei.intranet.ca-hd.de`: PostgreSQL 16, the Django app
and its own Caddy, run by **Podman Compose + systemd**. Part of the
[`cartei_project`](https://github.com/CollegiumAcademicum/cartei_project) umbrella repo.

| Doc | For |
|-----|-----|
| [`operations.md`](operations.md) | Runbook: architecture, first setup, day-to-day, logs, updates, migrations, backups and restore, cartei_vision |
| [`identity.md`](identity.md) | Keycloak login, FreeIPA groups and rights, service account, email source of truth, clearance grant, impersonation |

## Files

| File | What |
|------|------|
| `setup-db.sh`, `setup.sh` | One-time bootstrap (`curl … \| bash`), run in this order on the VM |
| `docker-compose.db.yaml`, `cartei-db.service` | PostgreSQL |
| `docker-compose.yaml`, `cartei.service` | `migrate` (Alembic) → `app` (gunicorn) → `caddy` |
| `cartei-update.{service,timer}` | Nightly image pull + restart (04:00) |
| `cartei-backup.{service,timer}`, `backup.sh`, `test-backup.sh` | Nightly encrypted backup to Cloudflare R2 (03:30) |
| `cartei-vision.{container,timer}`, `vision.env.example` | Nightly enrollment-proof verification (04:30) |
| `setup-staging.sh`, `staging/` | Staging: the `test` branch with made-up data ([Staging](operations.md#staging)) |
| `start.sh`, `stop.sh`, `start-db.sh`, `stop-db.sh` | Manual start/stop |
| `Caddyfile`, `certs/`, `data/` | TLS proxy config and state |

Config lives in `/tank/cartei/.env` (from `.env.example`); the deploy dir is
`/tank/cartei`, symlinked as `~/cartei`.
