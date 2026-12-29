# CArtei — Identity, rights and accounts

How people get into CArtei and what decides their rights: Keycloak login, FreeIPA
groups, the service account CArtei writes to FreeIPA with, and the high-privilege
features (clearance grant, impersonation). Operations (VM, deploy, backups, logs)
are in [`operations.md`](operations.md); the role → capability rules in the code
are in the umbrella repo's [`docs/access-rights.md`](https://github.com/CollegiumAcademicum/cartei_project/blob/main/docs/access-rights.md).

- [Login (Keycloak)](#login-keycloak)
- [Email: FreeIPA is the source of truth](#email-freeipa-is-the-source-of-truth)
- [LDAP account provisioning](#ldap-account-provisioning)
  - [Confidentiality clearance grant](#confidentiality-clearance-grant-cartei65)
  - [AG/INI self-service](#agini-self-service-dashboard-meine-ags)
- [Impersonation access](#impersonation-access)

## Login (Keycloak)

Login is OIDC against Keycloak, realm `collegium` (`https://id.ca-hd.de/realms/collegium`),
which federates FreeIPA. CArtei never sees a password. LDAP is still used by the
read-only `cartei-bind` bind for member lookups (admin portal sync, AG-Abfragen)
and by provisioning — not for login.

Identity is FreeIPA's **`ipaUniqueID`** (claim of the same name): a login finds
the tenant by `intranet_uuid` and follows uid renames (`preferred_username`). A
login never creates a tenant: tenants come from the Mietverwaltung (or the
provisioning below); a login without a matching tenant gets in tenant-less. A login is refused if the claim is missing, the user is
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

**AG Werkstatt (CArtei#255):** members of `cartei_werkstatt` (`CARTEI_WERKSTATT_GROUP`)
edit room furniture (Ausstattung) and see/fix room and WG damages, nothing else.
Like Öffentlichkeit a dedicated group, not `ag.werkstatt`. One-time setup:

```bash
ipa group-add cartei_werkstatt --desc="CArtei: AG Werkstatt edits Ausstattung, sees/fixes damages"
ipa group-add-member cartei_werkstatt --users=<uid>[,<uid>...]
```

`manage.py check` fails (`cartei.E001`) if a role maps to a group login can never
sync, so a new rights group without its `CARTEI_*_GROUP` setting is caught early.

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

**Staging** has its own clients `cartei-staging` and `cartei-staging-stepup`: repeat
steps 2, 3 and 5 for `cartei-staging` with Valid redirect URIs
`https://cartei-staging.ca-hd.de/oidc/callback/`, Valid post logout redirect URIs
`https://cartei-staging.ca-hd.de/`, Web origins `https://cartei-staging.ca-hd.de`,
and create `cartei-staging-stepup` like `cartei-stepup` (below) with redirect URI
`https://cartei-staging.ca-hd.de/stepup/callback/`. Put both secrets into
`/tank/cartei-staging/staging/.env`.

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
# Leave empty to trust LDAP_CA_CERT_PATH (FreeIPA's internal CA); plain "true"
# rejects FreeIPA's self-signed CA. Never set "false".
IPA_VERIFY_SSL=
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

**New AG/INI group → also run** `ipa group-add-member-manager <cn> --users=cartei_user_management`
(and `--users=cartei_staging_user_management` for staging), or CArtei's join/leave/remove
for it fails with an IPA error.
List what it manages: `ipa group-find --membermanager-users=cartei_user_management --pkey-only`.

**Staging service account (`cartei_staging_user_management`):** give it the same
`CArtei User Provisioner` role and `ag.*`/`in.*` member-manager grants as prod,
and explicitly **do not** add it as member manager of `confidentiality_clearance`
(so clearance grants are blocked by FreeIPA itself):

```bash
ipa user-add cartei_staging_user_management --first=CArtei --last="Staging Service" --password
ipa role-add-member 'CArtei User Provisioner' --users=cartei_staging_user_management
for g in $(ipa group-find --sizelimit=0 --pkey-only | awk '/Group name: (ag|in)\./{print $3}'); do
  ipa group-add-member-manager "$g" --users=cartei_staging_user_management
done
```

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
