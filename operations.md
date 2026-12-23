# CArtei — Operations

Runbook for deploying and running CArtei. Runtime is **Podman + systemd** on
one dedicated VM, **cartei** (`cartei.intranet.ca-hd.de`, `10.10.1.131`; moved from pod0 on 2026-11-25). SSH + sudo: FreeIPA `admins` and `cartei_sysadmins` (HBAC `allow_cartei_sysadmins`, sudo rule `cartei_sysadmins_sudo`) plus local `core`. sshd enforces the same set via `AllowGroups admins cartei_sysadmins core` in `/etc/ssh/sshd_config.d/01-hardening.conf` (not in this repo). The CArtei app group `cartei_admin` is nested in `cartei_sysadmins`, so CArtei admins get SSH + sudo; extra shell-only admins go directly into `cartei_sysadmins`. All commands assume the deploy dir `/tank/cartei` (symlinked `~/cartei`).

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
IPs would require enabling the **PROXY protocol** on the shared ingress stream
server, which applies to *every* service it fronts (office, cloud, mattermost,
gitlab, …) and would break any backend not configured to accept it — an
org-wide change, not a cartei one. Until then, use **User-Agent** (which does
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
bash ~/cartei/start.sh                  # pull images + start
bash ~/cartei/stop.sh                   # stop
sudo podman logs -f cartei_app_1       # app logs (containers are root's: use sudo)
sudo podman logs -f cartei_postgres_1
```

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

**2. Cloudflare R2** — create a bucket and an R2 API token (Object Read & Write),
then configure the rclone remote on the VM. Either copy the template:
```bash
cp /tank/cartei/rclone.conf.example /tank/cartei/rclone.conf   # fill in token + endpoint
chmod 600 /tank/cartei/rclone.conf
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
  | podman exec -i cartei_postgres_1 psql -U cartei cartei
```

## Login (Keycloak)

Login is OIDC against Keycloak, realm `collegium` (`https://id.ca-hd.de/realms/collegium`),
which federates FreeIPA. CArtei never sees a password. LDAP is still used by the
read-only `cartei-bind` bind for member lookups (admin portal sync, AG-Abfragen)
and by provisioning — not for login.

Identity is FreeIPA's **`ipaUniqueID`** (claim of the same name): a login finds
the tenant by `intranet_uuid`, creates it on first login, and follows uid renames
(`preferred_username`). A login is refused if the claim is missing, the user is
not in `LDAP_REQUIRE_GROUP` (`confidentiality_clearance`), or an existing tenant
has the same uid but a different uuid (fix: relink on the tenant page, admin only).
Rights groups are matched by the **cn** of the `CARTEI_*_GROUP` DNs against the
`groups` claim. A group without an `ag.`/`gr.`/`in.` prefix reaches CArtei **only**
through such a setting: naming it in `TENANT_GROUP_*` alone is not enough.

**AG Öffentlichkeit (CArtei#242):** members of `cartei_oeffentlichkeit`
(`CARTEI_OEFFENTLICHKEIT_GROUP`) see every tenant's Photoerlaubnis pill and may
read/download the Photoerlaubnis PDF, no other document type, no upload/revoke.
Keep it a dedicated group with the AG's responsible members, not
`ag.oeffentlichkeit` (self-joinable through CArtei). One-time setup (FreeIPA admin):

```bash
ipa group-add cartei_oeffentlichkeit --desc="CArtei: AG Öffentlichkeit reads Photoerlaubnisse"
ipa group-add-member cartei_oeffentlichkeit --users=<uid>[,<uid>...]
```

**Permissions are re-checked every 15 minutes** (CArtei#69, `SessionRefresh` +
`OIDC_RENEW_ID_TOKEN_EXPIRY_SECONDS`): the next page load after that silently
re-authenticates against Keycloak (`prompt=none`), which re-runs the login sync —
groups, clearance, email. So a FreeIPA group change takes effect within ~15 min.
Refused (clearance removed, account disabled) → logged out. Keycloak session
expired → sent to the Keycloak login, then back to the page. Consequence: a cartei
session lives only as long as the Keycloak SSO session (realm settings →
Sessions: *SSO Session Idle/Max*), not Django's 2-week cookie. Only page loads
(GET) re-check; form POSTs are never interrupted. While impersonating, the
impersonator is re-checked; the target's groups stay as of their last login.

`.env`: `KEYCLOAK_REALM_URL`, `OIDC_RP_CLIENT_ID` (default `cartei`), `OIDC_RP_CLIENT_SECRET`.

One-time Keycloak setup (admin console, realm `collegium`):

1. **User federation → ldap → Mappers → Add mapper**: type `user-attribute-ldap-mapper`,
   name/User Model Attribute/LDAP Attribute all `ipaUniqueID`, Read only on.
   Keycloak ≥ 24 (declarative user profile): also add `ipaUniqueID` under
   **Realm settings → User profile** (admin view/edit only), else it is dropped.
   Check that the group mapper imports `confidentiality_clearance` and the `cartei_*` / `ag.*` groups.
2. **Clients → Create client**: OpenID Connect, Client ID `cartei`; Client authentication **on**;
   Standard flow only. Valid redirect URIs `https://cartei.ca-hd.de/oidc/callback/`,
   Valid post logout redirect URIs `https://cartei.ca-hd.de/`, Web origins `https://cartei.ca-hd.de`.
   **Credentials** tab → copy the secret into `OIDC_RP_CLIENT_SECRET`.
3. **Clients → cartei → Client scopes → cartei-dedicated → Add mapper → By configuration**:
   - *Group Membership*: Token Claim Name `groups`, **Full group path off**, Add to userinfo on.
   - *User Attribute*: User Attribute `ipaUniqueID`, Token Claim Name `ipaUniqueID`, type String, Add to userinfo on.
4. **Realm settings → General**: "Edit username" off (the uid comes from FreeIPA).
5. Verify: **Clients → cartei → Client scopes → Evaluate**, pick a user → *Generated user info*
   must contain `preferred_username`, `ipaUniqueID` and `groups` (incl. `confidentiality_clearance`).

## Email: FreeIPA is the source of truth

Decided 2026-10-30 (CArtei#70), replacing the earlier "DB is SSOT" model and its
nightly drift check.

| Tenant | Where the email lives | `tenant.email` is |
|--------|-----------------------|-------------------|
| has an intranet account (`intranet_uuid` set) | FreeIPA `mail` | a **cache** |
| no account yet / account deleted (moved out) | only CArtei | the **only copy** |

How the cache stays current (`tenant.email_refreshed_at` = last confirmed against FreeIPA, `NULL` = never):

- **Before every send**, `app/emails.current_email(tenant)` looks the account up in
  LDAP by `ipaUniqueID` and refreshes `tenant.email`. No account, or LDAP down →
  the cached value is used (logged), so mail still goes out.
- **At every login** the Keycloak `email` claim refreshes it.
- **Who may edit in CArtei** (CArtei#230, `app/email_rights.py`) depends on the
  account, looked up live by `ipaUniqueID` on the tenant page (which also
  refreshes the cache):

  | Account | Admin | Mietverwaltung | Tenant |
  |---------|-------|----------------|--------|
  | exists (locked counts as existing) | edits, **written through** | read-only | read-only + link to the Keycloak account page |
  | none / deleted | edits, local only | edits, local only | — |
  | LDAP down | edits, local only + warning | edits, local only + warning | read-only + link |

  Write-through = FreeIPA first (`user_mod`, as `cartei_user_management`), then the DB; if
  FreeIPA refuses, the edit is rejected. A local edit while LDAP is down is
  overwritten by the next refresh (the editor is told so). Profile setup shows
  the address read-only and re-reads it on every load, so a fix on the account
  page unblocks setup. The link target is `ACCOUNT_SELF_SERVICE_URL` (default
  `<KEYCLOAK_REALM_URL>/account/`).
- **Edits outside CArtei** (FreeIPA UI, Keycloak account page — the federation is
  WRITABLE) are legitimate and simply picked up by the next refresh. Do **not**
  lock `mail` self-service in FreeIPA.
- Other pages that only *display* an email show the cache (no LDAP call per page
  view); only the tenant page and profile setup look the account up.
- `email_refreshed_at`-only updates write no `entity_history` row (the audit
  trigger skips updates that touch only excluded columns).

Rule of thumb for new code: anything that **sends** mail resolves the recipient via
`current_email(tenant)`, never `tenant.email` directly.

## LDAP account provisioning

Mietverwaltung creates the tenant first, then provisions a FreeIPA account from
the DB row via the "Intranet-Account anlegen" button (CArtei → IPA JSON-RPC,
`app/ldap_utils.provision_ldap_account`), which sets FreeIPA `mail` from
`tenant.email`. Admins can instead link an existing account on the tenant page
("Verknüpfen"). Provisioning and the email write-through need these `.env` vars on the VM:

```
IPA_SERVER=ipa.intranet.ca-hd.de
IPA_PROVISION_USER=cartei_user_management
IPA_PROVISION_PASSWORD=...
IPA_VERIFY_SSL=true
```

The `cartei_user_management` service account must get a **least-privilege** role — **not** the
stock "User Administrators" privilege, which also grants password resets, SSH-key
management and full `user-mod`. CArtei only needs to add users and write `mail`:

```bash
# add-user (default perm; handles DNA uidNumber, krb principal, etc.)
#   -> built-in "System: Add Users"
# user-add also creates a User Private Group, which needs read on the UPG
# Managed-Entries definition -> built-in "System: Read UPG Definition"
#   (without it: "Insufficient access: Could not read UPG Definition originfilter")
# ...and adds the user to the default group (ipausers), writing its member attr
#   -> built-in "System: Add User to default group"
#   (without it: "Insufficient 'write' privilege to the 'member' attribute of
#    entry 'cn=ipausers,...'")
# user-add --random also SETS a password -> needs "System: Change User password"
#   (without it the user entry is created but the call errors on the password
#    step: account exists, CArtei never links it, no welcome mail)
# write ONLY the mail attribute (CArtei -> FreeIPA email write-through on edit)
ipa permission-add 'CArtei Modify user mail' --type=user --attrs=mail --right=write

ipa privilege-add 'CArtei User Provisioning'
ipa privilege-add-permission 'CArtei User Provisioning' \
  --permissions='System: Add Users' \
  --permissions='System: Read UPG Definition' \
  --permissions='System: Add User to default group' \
  --permissions='System: Change User password' \
  --permissions='CArtei Modify user mail'
ipa role-add 'CArtei User Provisioner'
ipa role-add-privilege 'CArtei User Provisioner' --privileges='CArtei User Provisioning'
# cartei_user_management is a dedicated FreeIPA *user* (password auth, IPA JSON-RPC login) —
# a separate identity from the read-only LDAP bind account. Not a host/service.
ipa role-add-member  'CArtei User Provisioner' --users=cartei_user_management
```

NOT granted (deliberately): `System: Modify Users`, `System: Manage User SSH Public
Keys`, certificate perms, `System: Remove Users`.
`System: Change User password` IS granted — `user-add --random` sets the one-time
password as part of the add, which requires it. This is the one sensitive
capability the account holds (it can set/reset user passwords); emailing a temp
password to a new tenant is impossible without it. The password is set expired, so
the tenant must change it on first login; CArtei receives it for onboarding delivery.

### Confidentiality clearance grant (CArtei#65)

Approving a Vertraulichkeitserklärung can add the tenant to the FreeIPA group
`confidentiality_clearance` (= `LDAP_REQUIRE_GROUP`). `cartei_user_management` does this via
IPA JSON-RPC (`group_add_member` / `group_remove_member`), as a FreeIPA
**member manager** of that one group (write on its `member` attribute, nothing else):

```bash
ipa group-add-member-manager confidentiality_clearance --users=cartei_user_management
```

Who may grant: create the FreeIPA group `cartei_grant_confidentiality_clearance`,
add the granters, and make sure the Keycloak `groups` claim carries it. Env var
(default shown; blank falls back to it):

```
CARTEI_GRANT_CLEARANCE_GROUP=cn=cartei_grant_confidentiality_clearance,cn=groups,cn=accounts,dc=intranet,dc=ca-hd,dc=de
```

**Passkey step-up (CArtei#100).** An open CArtei tab is not enough to grant: the
grant needs a passkey login from the last 5 minutes. Without one CArtei sends the
granter to `/stepup/` → Keycloak with the dedicated client **`cartei-stepup`**,
whose browser flow holds **only** the WebAuthn passwordless authenticator (no
cookie, no password, no OTP): always exactly one passkey prompt. Back at
`/stepup/callback/`, CArtei checks state, PKCE, nonce, signature/expiry, issuer
and audience, and that the passkey's `ipaUniqueID` is the logged-in granter; the
login session is not touched. The granter then confirms again.

One-time Keycloak setup (realm `collegium`), with `kcadm.sh` inside the
`keycloak` container:

```bash
kc() { sudo podman exec keycloak /opt/keycloak/bin/kcadm.sh "$@" --config /tmp/kcadm.config; }
# login: sudo podman exec -it keycloak /opt/keycloak/bin/kcadm.sh config credentials \
#   --config /tmp/kcadm.config --server http://localhost:8080 --realm master --user <admin>
R=collegium
```

1. Passkey policy (*Authentication → Policies → Webauthn Passwordless Policy*):
   entity name `Collegium Academicum`, relying party ID empty (= `id.ca-hd.de`),
   user verification **required**, require discoverable credential **Yes**;
   *Required actions*: **Webauthn Register Passwordless** enabled (not default).
2. Flow `passkey-only` (top level, one execution, Required):
   ```bash
   kc create authentication/flows -r $R -s alias=passkey-only -s providerId=basic-flow \
     -s topLevel=true -s builtIn=false -s 'description=CArtei step-up: passkey only'
   kc create authentication/flows/passkey-only/executions/execution -r $R \
     -s provider=webauthn-authenticator-passwordless
   # set it Required: kc update authentication/flows/passkey-only/executions -r $R \
   #   -b '{"id":"<id>","displayName":"<name>","requirement":"REQUIRED","priority":<prio>}'
   #   (id/displayName/priority from: kc get authentication/flows/passkey-only/executions -r $R)
   ```
   Not bound to the realm.
3. Client `cartei-stepup`: confidential, standard flow only, redirect URI
   `https://cartei.ca-hd.de/stepup/callback/`, PKCE `S256`, *Authentication flow
   overrides → Browser Flow* = `passkey-only`, and a user-attribute mapper like
   on `cartei`: user attribute `LDAP_ID` (the federation's copy of
   `ipaUniqueID`) → claim `ipaUniqueID`, ID token only. Its secret goes into `.env`:
   ```
   OIDC_STEPUP_CLIENT_ID=cartei-stepup
   OIDC_STEPUP_CLIENT_SECRET=<Clients → cartei-stepup → Credentials>
   ```
   then `sudo systemctl restart cartei.service`.
4. Granters register a passkey once: account console
   (`https://id.ca-hd.de/realms/collegium/account`) → *Signing in* → *Passkey*.
   Without one the step-up fails and the grant stays blocked.

Check: grant once — Keycloak asks only for the passkey, and the grant goes through
on the second confirm. A wrong or missing secret shows "Passkey-Bestätigung
fehlgeschlagen" (details in the app log). `CARTEI_STEPUP_DEV_BYPASS=true` skips
the check, but only with `DEBUG=true` (local `/dev-login/` has no Keycloak).

Behaviour: granting is one-shot — CArtei never re-adds the group on its own, so a
manual removal in FreeIPA sticks. Revoking an approved Vertraulichkeitserklärung
removes the group. Every approval is logged in the append-only
`confidentiality_clearance_event` table.

On an existing install, retire the old drift check once (re-running `setup.sh` does it too):
```bash
sudo systemctl disable --now cartei-drift-check.timer
sudo rm -f /etc/systemd/system/cartei-drift-check.{service,timer} && sudo systemctl daemon-reload
```

### AG/INI self-service (dashboard "Meine AGs")

Users join and leave `ag.*` / `in.*` groups themselves from the dashboard, and
AG members add/remove members during an open engagement check (CArtei#36).
`cartei_user_management` is a FreeIPA **member manager** of each of those groups
(write on `member`, nothing else) — opt-in per group, so a group it doesn't manage
is refused by FreeIPA itself:

```bash
# all existing AG/INI groups
for g in $(ipa group-find --sizelimit=0 --pkey-only | awk '/Group name: (ag|in)\./{print $3}'); do
  ipa group-add-member-manager "$g" --users=cartei_user_management
done
```

**New AG/INI group → also run** `ipa group-add-member-manager <cn> --users=cartei_user_management`,
or CArtei's join/leave/remove for it fails with an IPA error.
List what it manages: `ipa group-find --membermanager-users=cartei_user_management --pkey-only`.

Check as `cartei_user_management` (`kinit cartei_user_management`):
`ipa group-add-member ag.<x> --users=<test>` works, the same on a `gr.*` group or
`admins` is refused.

FreeIPA scopes *which groups*, not *which user*: "only your own membership" and
"never a rights group" are CArtei checks. Therefore:

- **Never make `cartei_user_management` member manager of a rights group.** CArtei
  refuses any group named in a `CARTEI_*_GROUP`, `LDAP_REQUIRE_GROUP` or
  `TENANT_GROUP_*` setting anyway, as a second line.
- **Keycloak LDAP federation cache** must stay `MAX_LIFESPAN` with a short lifespan
  (1000 ms), or the 15-min silent re-check can revert a self-service change from a
  stale `memberOf`.
- `LDAP_SERVER_URI` and `IPA_SERVER` should point at the same FreeIPA server:
  CArtei re-reads `memberOf` right after the write, and replica lag shows up as
  "FreeIPA meldet die Änderung, aber …".

Every join/leave is logged in the append-only `ag_membership_event` table.

**Migrated 2026-12-11** from the old custom permissions `Manage AG INI Members` and
`edit_confidentiality_assignments` (checked as `cartei_user_management`: ag/in and
clearance writes work, `admins`/`gr.cluster` refused). For reference, the cleanup was:

```bash
ipa privilege-remove-permission 'CArtei User Provisioning' \
  --permissions='Manage AG INI Members' --permissions='edit_confidentiality_assignments'
ipa permission-del 'Manage AG INI Members'
ipa permission-del 'edit_confidentiality_assignments'
```

## Impersonation access

Impersonation is gated by the LDAP group in `CARTEI_IMPERSONATION_GROUP`
(default `cn=cartei_impersonation,...`). On every login and 15-min re-check `_sync_groups` maps
it to the `cartei_impersonation` Django group, granting/revoking by membership
just like the other rights groups. It is a **plain group, not `is_superuser`** —
so it confers exactly one capability and nothing implicit. Grant/revoke by
managing FreeIPA membership; no `auth_user` edits or redeploys needed.

```bash
ipa group-add cartei_impersonation --desc "CArtei: user impersonation"
ipa group-add-member cartei_impersonation --users=<uid>    # grant (effective within ~15 min)
ipa group-remove-member cartei_impersonation --users=<uid> # revoke (effective within ~15 min)
```

Membership grants exactly one thing: user impersonation. It does **not** grant
Mietverwaltung/admin/cluster capabilities — those come from the other
`CARTEI_*_GROUP` role groups — and it does **not require** them either. We
deliberately avoid Django's `is_superuser` for this: it is a loaded flag that the
Django admin, DRF, and many packages honor implicitly, so a plain group keeps the
blast radius to just the checks that name it.

The UI entry point (the "Benutzerübernahme" link) lives on the admin portal,
which is admin-only. So a member of `cartei_impersonation` who is **not** an admin
won't *see* the link — but they are **not forbidden**: the impersonation views
themselves are not admin-gated, so impersonation works without admin rights (the
link is merely hidden). If you want someone to impersonate, the impersonation
group alone is enough; admin is not required.

Caveat: impersonation means "act as any member who is not themselves in
`cartei_impersonation`," so a member can assume e.g. a Mietverwaltung user's
session and wield that user's rights for the session. It grants only the
impersonation entry point, but that is itself high-privilege — keep membership
tight. Every start and stop is recorded in the append-only `impersonation_event`
audit table.

The local dev account (`seed_dev_data`) is added to this group so impersonation
can be exercised locally; it signs in at `/dev-login/` (Django's ModelBackend,
only with `DEBUG=true`), not Keycloak, so the login sync never touches it.

## cartei_vision (enrollment-proof auto-verification)

Runs on the **cartei VM** as a nightly one-shot Podman Quadlet, installed by
`setup-db.sh` (`cartei-vision.container` → generated `cartei-vision.service`,
fired by `cartei-vision.timer` at 04:30). Image:
`ghcr.io/collegiumacademicum/cartei-vision:latest` (built from `cartei_vision` +
`cartei_db` by that repo's `docker.yaml` workflow). The quadlet sets
`Pull=newer`, so each nightly run pulls a fresh image itself — the VM needs
no update timer. Trust anchors are baked into the image; no host trust dir is
needed.

One-time setup — create the least-privilege role and set its password:
```bash
# grant/revoke SQL lives in cartei_db (least-priv role for cartei_vision)
podman exec -i cartei_postgres_1 psql -U cartei cartei -c \
  "ALTER ROLE cartei_vision LOGIN PASSWORD 'CHANGE_ME';"
nano /tank/cartei/vision.env      # DATABASE_URL with that password
```

Run manually / check:
```bash
sudo systemctl start cartei-vision.service
sudo journalctl -u cartei-vision.service --no-pager | tail
systemctl list-timers cartei-vision.timer
```
