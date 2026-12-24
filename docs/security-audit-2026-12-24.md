# Security audit — prod host and deployed repositories

**Date:** 2026-12-24 (Africa/Lagos)
**Scope:** `dejis-cloud` at `217.217.227.185` / `100.88.191.109`, the production
containers, all Cloudflare Tunnel public hostnames, and the repositories in
`/Users/mac/Dev/Repos` (focus: the deployed projects `sentinel-v2`,
`bufferflow`, `sequent`, and the `dejis-cloud-infra` configuration).
**Mode:** Read-only. No remediation was applied. Two probe rows created during
live testing were deleted (see Appendix A).

No secret values are reproduced in this report.

---

## 1. Bottom line

The box is **not safe to leave as-is**. Four concrete problems combine into a
direct, unauthenticated path to sensitive data and control planes:

1. Sentinel's `POST /v2/auth/demo-login` is live in production. It issues a
   working session for **any** username and accepts a caller-supplied `role`.
   I verified this by creating and then deleting a throwaway user. The single
   production `owner` username is in the public `/users` list, so this is also
   an existing-owner takeover path.
2. Sequent (port 3003) has **no authentication or authorization at all**.
3. Bufferflow (port 3001) reports `{"required":false}`; its control plane is
   open to the internet.
4. The four app ports (`3000`–`3003`) are bound to `0.0.0.0`; UFW does not
   filter Docker-published ports. All four answer on the public IP, bypassing
   Cloudflare entirely.

Underneath those, Postgres has `local all all trust` and world-writable
(`0777`) socket directories shared by six app containers. I proved that an
unrelated UID can connect as the `postgres` superuser with no password. Any
RCE in any of those containers would therefore own every database, regardless
of the per-app database role.

There are also multiple unauthenticated Sentinel read/write routes
(guild configuration and verification logs, pond hardware controls, the
battlestats ledger, a war WebSocket, Discord-identity "bot" routes), and the
current Sentinel database password is committed in git history.

### Severity summary

| # | Finding | Severity | Evidence |
|---|---|---|---|
| C1 | Sentinel `/v2/auth/demo-login` auth bypass + owner takeover | **Critical** | Confirmed live (probe cleaned up) |
| C2 | Sequent has no auth on its control plane | **Critical** | Confirmed live |
| C3 | Bufferflow auth is disabled (`required:false`) | **Critical** | Confirmed live |
| C4 | Postgres `trust` local auth + 0777 sockets across all app containers | **Critical** | Confirmed live |
| C5 | App ports exposed on origin IP, bypassing Cloudflare/UFW | **Critical** | Confirmed live |
| H1 | Unauthenticated guild read + write routes (PII, bot configuration) | **High** | Reads confirmed live; writes code-confirmed |
| H2 | Unauthenticated pond sensor + pump control | **High** | Code-confirmed; reads confirmed live |
| H3 | Battlestats ledger admin routes unprotected (Elysia hook-order) | **High** | Reads confirmed live; writes code-confirmed |
| H4 | Unauthenticated subversive-war WebSocket snapshot | **High** | Confirmed live |
| H5 | "Bot-only" routes trust caller-supplied Discord user ID | **High** | Code-confirmed |
| H6 | Current prod Sentinel DB password in git history | **High** | Confirmed matches live DATABASE_URL |
| H7 | R2 access keys in `/root/.bash_history` | **Medium-High** | Confirmed on host (not printed) |
| M1 | Unsigned/unbound OAuth state → login CSRF + open redirect | Medium | Code-confirmed |
| M2 | Discord access token in JS-readable cross-subdomain cookie, survives logout | Medium | Code-confirmed |
| M3 | Parent-domain cookie + subdomain-wide credentialed CORS + no CSRF tokens | Medium | Code-confirmed; CORS policy tested |
| M4 | Target-finder `satf_` tokens never expire | Medium | Code-confirmed |
| M5 | Merc contract UUID is a bearer capability for pause/resume | Medium | Code-confirmed |
| M6 | Public `/users` roster: discord/Torn IDs, 785 rows, cache-bypass amplification | Medium | Confirmed live |
| M7 | Full Swagger/OpenAPI exposed (247 paths) | Medium | Confirmed live |
| M8 | Tailnet SSH/root SSH hygiene, 9 stale root sessions | Medium | Confirmed on host |
| M9 | `:latest` images, root containers, `docker.sock` + host network in beszel-agent | Medium | Confirmed on host |
| M10 | Root CI deploy chain with mutable Actions and no host-key checking | Medium | Code-confirmed |
| M11 | Postgres default password fallback `:-postgres` | Medium | Code-confirmed |

---

## 2. Critical findings

### C1 — Sentinel `POST /v2/auth/demo-login` is an unauthenticated auth bypass

**Where:** `sentinel-v2/services/api/src/routes/v2/auth.ts:475`,
mounted via `v2/index.ts`; the container runs with `NODE_ENV=production`.

The handler is labelled "Demo Login (dev only)" but has no `NODE_ENV` guard and
no authentication of any kind. It:

- looks up `users.username = body.username`;
- creates the user if absent, with `role = body.role ?? "user"` stored verbatim;
- creates a 7-day `user_sessions` row and sets the `session` cookie (it also
  returns `sessionId` in the JSON body);
- returns the user record.

**What I verified**

- `POST /v2/auth/demo-login` with `{}` returned 422 schema validation, not 404
  → the route is mounted in production.
- With a unique throwaway username and no `role`, an unauthenticated request
  returned `success:true`, `role:"user"`, a session cookie, and
  `GET /v2/auth/me` returned that user with HTTP 200.
- I did **not** send `role:"owner"` anywhere; that escalation is evident from
  the code (`role = body.role ?? "user"`, inserted without validation).
- The one production `owner` account's username is present **exactly** in the
  public `/users` response (785 rows). Posting that username therefore logs in
  as the existing owner without even using `role`.

**Probe cleanup:** the throwaway user and its session were deleted from
`sentinel_db` with `DELETE 1` / `DELETE 1`; a follow-up count shows 0 such
users. Container logs show only my single `demo-login` hit in the last 30
days. All 12 remaining users have a Discord ID, so there is no visible sign
of prior use — but this is not a full forensic review.

**Impact:** anyone on the internet can become an owner/admin of Sentinel.
Owner/admin can reach capital administration, guild configuration, API-key
management, and the rest of the control plane.

**Fix (P0):**

1. Delete the `/demo-login` route from the production build (or gate the whole
   module behind an explicit test-only boolean that defaults to false and is
   asserted at boot). Do not rely on a code comment.
2. Rotate all Sentinel sessions after deploy (`user_sessions`), and review
   `users`/`user_sessions` created in the last 90 days for unexplained rows.
3. Remove the owner/admin username from publicly readable rosters (this is
   independently needed for the PII issue in M6).
4. Add an automated test that `/v2/auth/demo-login` is 404 when
   `NODE_ENV=production`.

### C2 — Sequent (3003) has no authentication or authorization

**Where:** `sequent/src/index.ts` — Elysia app with CORS only, all handlers
trust the caller, including WebSocket `/ws`; no reverse proxy auth layer.
Verified on `https://sequent.ayodeji.name.ng` and reachable on the public IP.

**What I verified live (no state changed):**

- `GET /api/workflows` → 200 (returns workflow definitions)
- `GET /api/executions?limit=1` → 200
- `GET /api/stats` and `GET /api/health` → 200
- `POST /api/workflows/__authz_probe__/trigger` with `{}` → 404
  "Workflow definition not found", **not 401** — the auth boundary is absent.

**Code-confirmed writes:** `POST /api/workflows` (create/overwrite),
`POST /api/workflows/:id/trigger`, `POST /api/executions/:id/simulate-zombie`,
`POST /api/executions/:id/simulate-crash`, `POST /api/poison-pill/:id/resolve`.
The WebSocket at `/ws` broadcasts execution state. No RCE/SSRF was found in
the source (nodes are simulated), but the control plane and its data are
fully open, and the container also mounts the trusted Postgres socket (C4).

**Fix (P0):** take it off the public internet until it has auth. Options:
Cloudflare Access in front, per-user/session auth in the app (or signed API
key with a default-deny guard). Then add authorization tests. Keep origin
bound to loopback (C5).

### C3 — Bufferflow (3001) authentication is disabled

**Where:** `bufferflow/src/core/auth.ts:67-70` — `isAuthorized()` returns
`true` whenever `BUFFERFLOW_API_TOKEN` is unset; `docker-compose.yml` defaults
it to empty (`${BUFFERFLOW_API_TOKEN:-}`).

**Verified live:**

- `GET /api/auth/status` → `{"required":false}`
- `GET /api/config` → 200 with live configuration
- `Origin: https://evil.example` is reflected with
  `Access-Control-Allow-Credentials: true` on `/api/auth/status`.

With auth off, every `/api/*` route and `/ws` are open, including
`POST /api/config`, traffic start/stop/full-test, DLQ replay/delete, history
write, ingress, and metrics reset. `POST /api/traffic/start` accepts very high
target RPS values — a DoS lever.

**Fix (P0):** set a strong `BUFFERFLOW_API_TOKEN` in the server env and
restart, verify `/api/auth/status` says `required:true`, then change the
default to fail-closed. Stop accepting the token in `?token=` (it leaks into
logs; use the header / proper WS auth). Replace the permissive `cors()`
default with an exact-origin allowlist.

### C4 — Postgres local auth is `trust`; socket dirs are world-writable

**Where:** host `/var/lib/postgresql/18/docker/pg_hba.conf` and
`dejis-cloud-infra/docker-compose.yml` / `systemd/tmpfiles.d`. Both
`/var/run/postgres-sockets` and `/var/run/redis-sockets` are `0777`.

**Verified live:**

```
local   all   all   trust
host    all   all   127.0.0.1/32   trust
host    all   all   ::1/128        trust
```

and running `psql -U postgres` as UID 65534 (nobody) inside the postgres
container returned `postgres|t` — no password, superuser.

The socket directory is mounted into six containers: `sentinel-api`,
`sentinel-worker`, `sentinel-bot`, `sequent`, `bufferflow`, `glitchtip`.
So any code-execution in any of those (including the two completely
unauthenticated control planes) yields passwordless Postgres superuser over
the socket. Per-app DB roles and passwords provide no boundary here.
Redis's socket is also 0777; it does require a password, but the directory is
still replaceable/DoS-able.

**Fix (P0/P1):**

- Change local auth to `scram-sha-256` (existing cluster: edit `pg_hba.conf`
  and reload, or pass `--auth-local=scram-sha-256` appropriately), verify each
  app's `DATABASE_URL` password still works.
- Set `unix_socket_permissions=0770` and make the socket directories `0770`
  owned by a dedicated group; mount only to apps that need each socket.
- Rotate the Sentinel DB role password after the change. Consider separate
  role/DB boundaries and least-privilege grants if they are not already in
  place.
- Redis: `--unixsocketperm 0770`; same group approach.

### C5 — App ports are public on the origin IP; Docker bypasses UFW

**Verified from an outside workstation:**

| Port | Service | Direct-IP result |
|---|---|---|
| 3000 | Beszel (`cloud.ayodeji.name.ng`) | HTTP 200 |
| 3001 | Bufferflow | HTTP 200 |
| 3002 | Sentinel API / dashboards on many hostnames | HTTP 200 |
| 3003 | Sequent | HTTP 200 |
| 3005 | Glitchtip | connection refused (bound 127.0.0.1 — correct) |
| 8090 / 5432 / 6379 / 22 | not reachable from internet | no TCP |

`ufw status` is active with only `Anywhere on tailscale0 ALLOW`, but Docker's
own iptables chains accept published ports before UFW. `DOCKER-USER` is empty.
The apps are published as `0.0.0.0:port` and `[::]:port` (docker-proxy).

Cloudflare Tunnel ingress is a list of 12 public hostnames all pointing at
`http://localhost:<port>`. I saw 200s for all of them (no Cloudflare Access
302 in front). Important: even a perfect Cloudflare Access policy would not
protect the origin while these ports stay public.

**Fix (P0):**

- Bind app ports to `127.0.0.1` only, e.g. `"127.0.0.1:3002:3002"`. Cloudflared
  runs on the host and continues to reach them. Do this for Beszel,
  Bufferflow, Sentinel, Sequent (and any future service).
- Add a persistent `DOCKER-USER` drop rule (defence in depth) until all
  bindings are fixed; verify from an external network after redeploy.
- Keep Glitchtip the way it is (loopback + tunnel).
- Only then rely on Cloudflare Access as a second layer for admin hostnames
  (dashboard, cloud, swagger, bull, bufferflow, sequent, sentry). Do not put
  Access behind service-to-service API hostnames unless clients use service
  tokens.

---

## 3. High findings

### H1 — Sentinel guild routes: unauthenticated PII reads and bot-config writes

`guildRoutes` only `.use(authPlugin)` (it derives `user`); it installs no
authorization guard. These handlers are anonymously reachable:

- `GET /v2/guilds/:guildId/verification-logs` (line ~1727) — **confirmed
  live** with a real guild ID (from the public `GET /v2/guilds/server-types`).
  Returns `discordId`, `tornId`, `tornName`, `factionTag`, previous/new
  nickname, who triggered it, status/error.
- `GET /v2/guilds/:guildId/monitoring`, `/reaction-roles`, `/territories` —
  confirmed 200 with real guild IDs.
- `POST/PUT/DELETE /v2/guilds/:guildId/faction-mappings`,
  `/reaction-roles[/:messageId]`, `/monitoring[/:monitorId]` — code-confirmed
  to have no session/guild-admin check. Reaction-role writes call the bot's
  sync routine; monitoring writes alter what the bot monitors. The
  `faction-mappings` PUT/DELETE update by mapping id without constraining the
  guild id (cross-guild change possible).

Sibling routes (`config`, `channels`, `keys`, `merc/*`, stock alerts) do call
`verifyGuildAdmin`; these were missed. Guild IDs are not secret — they are in
the public listing.

**Fix (P0/P1):** require `verifyGuildAdmin` (or owner/admin) for every
`/v2/guilds/:guildId/*` route, on reads as well as writes; scope all
by-id mutations to both guild id and row id; return 404 rather than 200 to
non-members. Treat verification-log fields as PII.

### H2 — `/pond/*` exposes unauthenticated sensor data and physical pump controls

**Where:** `sentinel-v2/services/api/src/routes/pond.ts`, mounted in `app.ts`.
No auth of any kind:

- `POST /pond/data` — insert arbitrary sensor readings.
- `GET /pond/data/:deviceId` — returns readings (200, no auth).
- `GET /pond/control/:deviceId` — returns pump state **and inserts a row if
  the device id is unknown**.
- `POST /pond/control/:deviceId` — upserts `manual_mode`, `pump_in`,
  `pump_drain`, `simulate_breach`; the code comments say the ESP32 reads this
  to activate pumps or breach.

The database contains a real device control row for `pond_01`.

**Note on my sweep:** my unauthenticated GET sweep hit `/pond/control/1`,
which inserted a default `device_controls` row for device `1` at
`17:08:39.702899+00`. I deleted exactly that row (and nothing else). This
also demonstrates that a GET request is a write/DoS vector here.

**Fix (P0):** disable `/pond` on the public listener immediately. Add
per-device credentials (mTLS or HMAC-signed telemetry with nonce/timestamp
replay protection), allowlist device IDs, reject unknown devices on read, and
rate-limit. Do not expose physical actuation without authentication.

### H3 — Battlestats ledger admin guard skipped by Elysia route order

`v2/system.ts` mounts the four child ledger plugins at lines 27–30 **before**
installing its session derive and admin `onBeforeHandle` at lines 31–77.
Elysia applies lifecycle hooks only to routes registered after them. So the
admin guard used by sibling routes is not applied to
`battlestats-ledger`.

**Confirmed live (all 200 without a session):**
`GET /v2/system/battlestats-ledger/{state,logs,analytics,efficiency-data,preferences}`.
Other ledgers return 401. Code-confirmed write routes:
`POST .../reconcile` (queues a full re-index) and `PUT .../preferences`.

**Fix (P1):** add the guard inside the child plugin or register the parent
guard before `.use(child)`; add a composition test. Note also the guard reads
cookie `sentinel_session` while login sets `session` — normal owners cannot
use the intended `/v2/system/keys` routes (fails closed). Fix the cookie name
as part of the same pass.

### H4 — Unauthenticated subversive-war WebSocket sends a war snapshot

**Where:** `services/api/src/routes/ws-subversive-war.ts:81`. `token` is
optional; with no token the socket still subscribes and receives the initial
`war_snapshot` (faction 2013 fallback, targets, hospital queue, dibs,
opponent ids).

**Confirmed live:** connected to `wss://api.blasted-labs.tech/api/ws/subversive-war`
with no cookie/token and received `type: "war_snapshot"`.

**Fix (P1):** close unauthenticated sockets before subscribing; scope the
snapshot to the caller's faction; don't use a default faction for anonymous
clients.

### H5 — "Bot" routes trust a caller-supplied Discord user ID

These are unauthenticated and use only `body.discordUserId` as identity:
`/v2/subversive/dibs/{request,cancel-request,claim,release}-discord`,
`/v2/subversive/dibs/record-message`, and
`/v2/merc/targets/{claim,release}-discord`.

`resolveDiscordTornUser` only proves that the ID maps to a Torn account — not
that the caller is that user or the bot. Discord IDs are public (including via
`/users`). An attacker can cancel another member's standing dibs request,
claim/release targets on their behalf, and poison Discord message tracking.
Not exercised (would have required real identities).

**Fix (P1):** require a user session for user actions; for bot-only actions
require an HMAC-signed, timestamped bot credential (or an internal-only
listener), never an identity field in the body.

### H6 — Current production Sentinel database password is in git history

**Where (leaked value matches the live `sentinel-api` `DATABASE_URL`
password byte-for-byte, for role `sentinel_user` on `sentinel_db`):**

- `sentinel-v2` commit `631926dd4f` — `.github/workflows/deploy.yml:27` and
  `:41` (real password; replaced by a placeholder in `848a92a1b0`)
- commit `4ace068d6e` — `packages/database/index.ts:16-18` fallback
  `process.env.POSTGRES_PASSWORD || "<value>"` (removed only in
  `a53542dc8e`, 2026-12-07)
- commit `3f32cb392f` — `scripts/capital-ladder-backtest.ts:276-278`
- the same value is in `.env.development` and `.env.production`
  (untracked, but shared between dev and prod), and in unreachable git blobs

Both leaking commits are ancestors of `main`. The leak window was roughly
2026-09-01 to 2026-12-07. Because Postgres has `local ... trust` (C4), this
password is not the only DB weakness — but it is a live credential and must
be rotated.

**Fix (P0):** rotate `sentinel_user`'s password (and the local dev copy),
update `DATABASE_URL`, restart; then rewrite history (`git filter-repo`/BFG),
force-push, expire reflogs/unreachable objects, and treat existing clones and
forks as compromised. Rotating first makes the history rewrite safe. Enable
GitHub secret scanning/push protection.

### H7 — R2 access key + secret in `/root/.bash_history`

`/root/.bash_history` (mode 600, root-only) contains 4 `rclone config create /
update r2` lines with the R2 access key id and secret access key in plaintext.
Not printed here. Backup logs do not contain the env secrets I compared
(DISCORD_WEBHOOK_URL, REDIS_PASSWORD, POSTGRES_PASSWORD, Glitchtip secrets).

**Fix:** rotate the R2 API token, remove the history lines (and any shell
snapshots), use a restricted credential file / secret manager and a minimal
scoped R2 token. Check R2 audit logs for unexpected use.

---

## 4. Medium findings and hygiene

### M1 — OAuth `state` is unsigned and unbound
`routes/v2/auth.ts` encodes `returnTo`, `redirectUri`, `clientOrigin` into
base64url JSON with no signature and no nonce cookie; the callback trusts it.
Login CSRF (attacker's session attached to a victim) and arbitrary redirect
via `returnTo` are possible. Sign/HMAC the state, bind it to a nonce cookie,
allowlist post-login redirects.

### M2 — Discord access token in a JS-readable cookie that survives logout
`discord_meta` is deliberately `httpOnly:false`, has Domain
`.blasted-labs.tech`, and contains the Discord access token (scopes
`identify`/`guilds`). Any script on any sibling subdomain can read it. Logout
only clears the Sentinel session, not this cookie. Keep Discord tokens
server-side, encrypt at rest, clear/revoke on logout.

### M3 — Cookie/CORS/CSRF design
- Session cookie is shared across `.blasted-labs.tech` (SameSite=Lax does not
  separate same-site sibling subdomains).
- CORS trusts every subdomain of `blasted-labs.tech` and `ayodeji.name.ng`
  with `credentials:true` (as long as `Origin` is one of those). An unknown
  origin is correctly rejected — I checked `evil.example` gets no ACAO.
- Most cookie-auth writes have no CSRF token and no Origin assertion.
- Suggested: host-only per-app cookies; exact HTTPS origin allowlist; CSRF
  tokens/origin checks on all cookie-auth mutations; avoid suffix matching.

### M4 — Target-finder tokens never expire
`subversive-target-finder.ts:249-297` derives `satf_` tokens deterministically
(HMAC of `tornId:apiKeyHash`), sets `expiresAt` but never checks it; no
rotation/revocation. A leaked token stays valid while the user is active. Add
expiry + version check and revocation.

### M5 — Merc contract UUID is a bearer capability
`merc.ts:796-878` lets anyone with a contract UUID read its receipt;
`:880-959` toggles pause state with no auth/CSRF. Receipt URLs are shared, so
anyone with the link can pause/resume. Use a scoped, expiring token for the
toggle.

### M6 — Public PII roster + cache-bypass amplification
`GET /users`, `/api/users`, `/v2/elims/users`, `/api/elims/users` are public
and return 785 rows with Torn IDs, Discord IDs and Discord names (115 KB).
It is documented as intentional for Elims, but it is PII and it includes the
owner username. `?fresh=true` bypasses the 60s memo and can trigger up to five
1000-member Discord REST calls per request — anonymous amplification. Redact
IDs/restrict to signed-in members, and disallow `fresh` from anonymous callers.

### M7 — Full Swagger is public
`/swagger` and `/swagger/json` expose 247 paths with schemas; the host filter
is presentational and `api.blasted-labs.tech` gets the full spec. Not a secret
but useful to attackers. Keep it internal or behind Access if acceptable.

### M8 — SSH / tailnet hygiene
- `sshd`: `PermitRootLogin yes`, `PasswordAuthentication yes`,
  `X11Forwarding yes`, `AllowTcpForwarding yes`.
- Tailscale SSH is enabled and I reached prod as `root` via it. UFW allows
  **all** traffic from `tailscale0` (only root exists on the host).
- `who` showed 9 stale interactive root sessions (iOS/Mac clients) from
  Dec 10–21.
- No failed SSH attempts in the last 7 days (journal). I did not inspect the
  tailnet ACL.
**Fix:** `PasswordAuthentication no` and `PermitRootLogin prohibit-password`
(or `no` + non-root deploy user), disable X11 forwarding; prune tailnet
hosts and use least-privilege ACLs/tags; expire idle sessions and close the
stale ones; consider time-limited access.

### M9 — Container/runtime hardening
- Images: `postgres:18`, `redis:latest`, `beszel:latest`,
  `beszel-agent:latest`, app `:latest` tags — mutable tags are pulled on every
  deploy. Pin by digest.
- All containers except `sequent` (`USER bun`) and Glitchtip run as root;
  none set `cap_drop`, `no-new-privileges`, `read_only`, or memory/PID limits.
- `beszel-agent` has `network_mode: host` and mounts `/var/run/docker.sock:ro`.
  A read-only bind does not make the Docker API read-only; socket access is
  host-root-equivalent. Replace with a least-privilege socket proxy or remove
  Docker stats. Also remove host networking where possible.
- Ubuntu 26.04.1, unattended-upgrades active, no reboot pending. No
  fail2ban/auditd (less critical given tailnet-only SSH); consider auditd for
  host/API-access visibility.

### M10 — Deploy CI chain
`dejis-cloud-infra/.github/workflows/deploy.yml` and the repo workflows:
- deploys as `root` via Tailscale SSH, `StrictHostKeyChecking=no`;
- mutable Actions tags (`actions/checkout@v4`, `tailscale/github-action@v3`)
  holding `TS_OAUTH_*` secrets;
- no top-level `permissions:` in the infra workflow (default GITHUB_TOKEN
  scope); no GitHub Environment / required reviewer on the deploy job;
- all repos share the Tailscale tag `tag:ci` — a compromised workflow in one
  repo is not distinguishable at the ACL;
- tar stream is extracted as root; only exact `.env` is excluded and
  ownership may be preserved from the runner (UID 1001) — scripts are later
  `chmod +x` and executed by root cron. Use `--no-same-owner`, exclude
  `.env*`, deploy from a non-root user.
**Fix:** pin Actions to commit SHAs, set `permissions: contents: read` (plus
`packages: write` where needed), add environment protection/reviewers and
concurrency, use known_hosts/host CA, per-repo Tailscale credentials/tags with
scoped ACLs, non-root deploy user with tight sudo.

### M11 — Postgres default-password fallback
`docker-compose.yml:35` has `POSTGRES_PASSWORD: ${POSTGRES_PASSWORD:-postgres}`.
It is currently overridden by `.env`, but a missing var would silently create
a superuser with a guessable password. Use `${POSTGRES_PASSWORD:?…}` as Redis
and Glitchtip already do.

### Other hygiene observations
- Dev and prod share live secrets: Sentinel `TORN_API_KEY`, `ENCRYPTION_KEY`,
  `API_KEY_HASH_PEPPER`, `KLIPY_API_KEY`; Bufferflow dev/prod DB password;
  infra Redis password is also used by Sentinel. Rotate after separating.
- Local `.env*` files are mode 0644 on the Mac; server `.env` is 600. Use 600
  locally, and avoid passing secrets in argv where scripts currently do
  (`PGPASSWORD=…`, webhook URL to curl) — visible to local `ps`/`/proc`.
- Build cache (`portfolio-v2/.next/cache/.../*.sst`) contains a live
  RESEND_API_KEY; it is not in git or client bundles, but exclude/clean
  `.next/cache` from artifacts.
- Backup scripts themselves look careful: 0700 scratch dirs, MD5 verification,
  size tripwires, webhook not printed, no `set -x`. Server backup logs (644)
  contain no env secrets after I checked exact values.

---

## 5. What is properly protected (worth keeping)

- **Capital**: per-book/per-investor access resolution (`capital-access.ts`);
  `/me` and admin routes check ownership/role; capital WS rechecks access and
  is origin-gated.
- **Queue admin** (`/admin/queues`): requires admin/owner session or a
  constant-time token plus host and same-origin gates; anonymous returns 401.
- **Elims/giveaways/config/channels/keys/merc channels** etc. call
  `verifyGuildAdmin`/`verifyElimsAdmin`.
- **Chat** enforces room access via `satf_` Bearer; TT map routes scope by
  user; alliance key-pool requires admin.
- **Session basics**: random UUID server-side sessions with expiry, HttpOnly,
  Secure in production, SameSite=Lax.
- **Cloudflare CORS**: Sentinel rejects unknown origins (checked
  `evil.example`).
- **Network**: Postgres/Redis TCP disabled; Redis requires a password;
  Glitchtip is loopback-only; UFW default deny; SSH not reachable from the
  public internet (only via tailnet).
- **No privileged containers**; healthchecks present; no current tracked
  secrets at HEAD (the leak is historical); `.env` files are ignored; server
  `.env` and rclone config are 600.
- No evidence of prior `demo-login` use in the retained 30-day API logs or in
  the users table.

---

## 6. Remediation order

### Today (before anything else)
1. **Remove `/v2/auth/demo-login`** from production and redeploy. Then invalidate
   all Sentinel sessions and review recent users/sessions. (C1)
2. **Close the origin ports**: bind 3000–3003 to `127.0.0.1`, redeploy, and
   verify from an external host that they no longer answer. Use Cloudflare
   Access as an additional gate for admin hostnames only after this. (C5)
3. **Remove Sequent from the public internet** (no auth exists); set a strong
   `BUFFERFLOW_API_TOKEN` and verify `required:true`. (C2, C3)
4. **Fix Postgres local auth/socket perms** (`scram-sha-256`, 0770 group) and
   rotate `sentinel_user`'s password. (C4, H6)
5. Rotate the R2 key pair and scrub `/root/.bash_history`. (H7)
6. Disable `/pond/*` publicly; require device auth. (H2)

### This week
7. Add `verifyGuildAdmin` to all `/v2/guilds/:guildId/*` routes; scope by-id
   updates to the guild; treat verification log fields as PII. (H1)
8. Fix the battlestats hook order and the `sentinel_session` cookie-name bug;
   add a per-route auth test. (H3)
9. Authenticate the war WebSocket; require a bot credential or user session
   for Discord-identity routes. (H4, H5)
10. Sign OAuth state; remove the JS-readable Discord token cookie; replace
    parent-domain cookie + suffix CORS with host-only cookies and exact
    origins; add CSRF checks. (M1–M3)
11. Redact public rosters and stop `fresh=true` amplification; put Swagger
    behind internal access. (M6, M7)
12. Harden sshd/tailnet ACL; prune stale sessions. (M8)

### Prevention for future cases
- **Default-deny auth by construction.** Replace hand-written per-handler
  checks with a single authenticated router/macro at the root, with an
  explicit public allowlist. Put guards before child plugins (Elysia hook
  order is load-bearing) and test composition.
- **CI route inventory test.** Enumerate all HTTP/WS routes and assert every
  non-allowlisted route returns 401/403 without a session and 403 for a
  non-owner user. A new unprotected route should fail CI.
- **Authorization tests for IDOR**: every `:id` route should be tested with a
  second tenant's/user's ID.
- **Secrets**: secret manager, per-environment credentials, no fallbacks,
  rotate on developer offboarding. Enable GitHub push protection/secret
  scanning; never fix a leak with only a follow-up commit.
- **CI/CD**: pin actions and images, least-privilege token permissions,
  protected GitHub Environments, non-root deploy user, host-key verification,
  per-repo Tailscale tags/ACLs.
- **Monitoring**: alert on new user/session creation, unusual 2xx volume on
  sensitive endpoints, repeated 401/403s, new processes/listeners, Cloudflare
  Access denials. Keep audit logs (auditd / API access logs) and test restores
  of the R2 backups.
- **Quarterly drift check**: re-run this enumeration (public listeners,
  Cloudflare ingress, unauth route sweep) after every deploy.

---

## Appendix A — live probes and side effects

- `SSH` to `dejis-cloud` as root over Tailscale: read-only host/container
  inspection (`ss`, `ufw`, `nft`, `docker ps/inspect`, `psql`, logs).
- Probed `http://217.217.227.185:{3000,3001,3002,3003}` from the workstation:
  200 on all four; 3005/5432/6379/22 did not connect.
- Fetched `/swagger/json` (247 paths) and issued a **GET-only** sweep over the
  Swagger GET routes without a session. Observed statuses and the data
  summaries quoted above. GET `/pond/control/1` has an insert side effect:
  I detected the new `device_controls` row and deleted exactly that row.
- Created one throwaway Sentinel user via `demo-login` with no role
  (`audit-probe-1798132095`), verified `/v2/auth/me`, then deleted the session
  and user from `sentinel_db` (both `DELETE 1`); confirmed 0 rows left.
- Connected once to the war WebSocket with no token, read the first snapshot,
  closed.
- Did **not** execute any real write against Discord/bot routes, workflow
  triggers for existing IDs, reconciliation jobs, pond controls, queue jobs,
  or admin actions. All write findings are from source reading.

## Appendix B — files and references

- `sentinel-v2/services/api/src/routes/v2/auth.ts` (demo-login, OAuth state,
  cookie), `routes/v2/guilds.ts`, `routes/v2/system.ts`,
  `routes/v2/battlestats-ledger.ts`, `routes/pond.ts`,
  `routes/v2/subversive.ts`, `routes/v2/merc.ts`,
  `routes/ws-subversive-war.ts`, `middleware/cors.ts`,
  `middleware/swagger-domain-filter.ts`.
- `sequent/src/index.ts`, `sequent/src/core/*`.
- `bufferflow/src/index.ts`, `bufferflow/src/core/auth.ts`,
  `bufferflow/ui/src/lib/api.ts`.
- `dejis-cloud-infra/docker-compose.yml`,
  `dejis-cloud-infra/.github/workflows/deploy.yml`, `scripts/*.sh`,
  `systemd/tmpfiles.d/dejis-cloud-sockets.conf`.
- Host: `/var/lib/postgresql/18/docker/pg_hba.conf`,
  `/var/run/postgres-sockets`, `/var/run/redis-sockets`,
  `/etc/cloudflared/token`, `/root/.bash_history`.

*This report was produced with read-only access. Fixes are recommendations;
none were applied.*

---

## Appendix C — infrastructure remediation notes (2026-12-24 working tree)

Implementation of C4, C5, M9 (images), M11 and the host-side part of M8 in
`dejis-cloud-infra`. These are **tracked, uncommitted working-tree changes**;
the lead applies them on the host. No prod mutation was performed while
preparing them.

### Files

- `docker-compose.yml` — digest-pinned images (postgres, redis, beszel,
  beszel-agent, glitchtip); postgres `user: "999:999"`, `-c hba_file=...`,
  `-c unix_socket_directories=/var/run/postgresql`,
  `-c unix_socket_permissions=0770`, `POSTGRES_INITDB_ARGS` SCRAM only,
  `POSTGRES_PASSWORD: ${POSTGRES_PASSWORD:?...}`, read-only
  `./postgres/pg_hba.conf` mount; Redis `--unixsocketperm 0770`; Beszel
  `127.0.0.1:${BESZEL_PORT:-8090}:8090`; GlitchTip `group_add: ["999"]`.
- `postgres/pg_hba.conf` — new: SCRAM-SHA-256 for local + loopback, explicit
  reject for non-loopback TCP, no trust/peer.
- `systemd/tmpfiles.d/dejis-cloud-sockets.conf` — postgres dir `root:999 0770`,
  redis dir `999:999 0770`.
- `scripts/harden-docker-firewall.sh` — new: idempotent `DOCKER-USER`
  default-drop for public ingress (IPv4+IPv6), allowing established, `lo`,
  `tailscale0`, `docker0`, `br-+`; `apply|remove|status`.
- `systemd/system/dejis-docker-firewall.service` — new oneshot unit that runs
  the script after docker at boot, `PartOf=docker.service`.
- `systemd/ssh/00-dejis-hardening.conf` — tracked copy of the dropin already
  applied on the host (`PermitRootLogin prohibit-password`,
  `PasswordAuthentication no`, `KbdInteractiveAuthentication no`,
  `X11Forwarding no`). `AllowTcpForwarding` left on (break-glass `ssh -L` for
  loopback-only admin UIs); document residual.
- `README.md` — design, rollout/verify/rollback commands, Redis/socket-dir
  sections, Beszel/GlitchTip command updates, repository structure.
- Image digests verified against the prod images' `RepoDigests`;
  `docker compose -f - config` and `docker compose -f - pull --dry-run`
  (stdin, prod `.env`, no host writes) exited 0.

### Why the running cluster's `pg_hba.conf` is not edited

The live trust rules are in `$PGDATA/pg_hba.conf`
(`/var/lib/postgresql/18/docker/pg_hba.conf`). `-c hba_file=...` makes Postgres
ignore that file and read the tracked, read-only mount
(`/etc/postgresql/pg_hba.conf`) on the next container start. `pg_reload_conf()`
alone cannot change `hba_file` (startup parameter); the first rollout needs
`docker compose up -d postgres` (or a restart). All prod roles already have
`SCRAM-SHA-256` verifiers and `password_encryption=scram-sha-256` (read-only
inspection of `pg_authid`), so no password re-hash is needed. Every ad-hoc
`docker exec postgres psql`/`pg_dump` now needs `PGPASSWORD`; backup scripts
already pass it. The CI "Enable pg_stat_statements" step needed the same —
reported to and fixed by `ci-hardening` in `.github/workflows/deploy.yml`
(`sh -c 'PGPASSWORD="$POSTGRES_PASSWORD" exec "$@"' _ psql ...`), along with
the socket-dir setup step (`chown 0:999`, `chmod 0770` postgres; `999:999`
`0770` redis).

### Gotchas that shaped the implementation

1. **Postgres entrypoint widens the socket dir.** postgres:18's
   `docker-entrypoint.sh` runs `chmod 03775 /run/postgresql` whenever it starts
   as root (or owns the dir) — with a root-run container the tmpfiles `0770`
   would become `3775` on every start. Running the server as `user: "999:999"`
   against a dir owned `root:999` makes that chmod fail harmlessly. This is why
   tmpfiles sets the postgres dir to `root:999`, not `999:999`. `/var/lib/postgresql`
   is `999:999 1777` in the image, so a fresh named volume still works as 999.
   The socket file itself is `chmod`ed explicitly by PostgreSQL
   (`Setup_AF_UNIX`), so `unix_socket_permissions=0770` is exact and NOT
   masked by umask.
2. **Non-root consumers need gid 999.** Prod inspection: `glitchtip` runs
   `app:app` (uid/gid 5000), `sequent` runs `bun` (1000:1000); the sentinel-*
   and bufferflow containers run as root today. GlitchTip got
   `group_add: ["999"]` here; **sequent's compose (owned by sequent-fix) must
   add the same and be deployed with/before this change**, otherwise sequent
   loses Postgres access with EACCES. Same applies to any non-root container
   mounting the Redis socket.
3. **POSTGRES_INITDB_ARGS** only matters for a brand-new `PGDATA`; it makes the
   generated `$PGDATA/pg_hba.conf` SCRAM-only as a fallback.
4. **Digest pins** are the exact repo digests the prod images already have
   (`docker image inspect -f '{{.RepoDigests}}'`); compose was rendered with
   them and `docker compose config` accepts the refs. A future upgrade is a
   deliberate digest bump, not a `pull`-changes-everything tag.
5. **DOCKER-USER rule must not break egress.** The chain returns for
   established flows and for traffic arriving on `br-+`/`docker0` (Docker's own
   DOCKER-FORWARD accepts by ingress bridge), plus `lo` and `tailscale0`;
   only new public-interface ingress is dropped. Do not use a blanket
   `-i != lo DROP`. Tailnet ingress stays allowed to match UFW; public ingress
   is the C5 risk. Apply only after the loopback bindings are live.

### Host rollout order (lead, as root)

1. Sync the working tree (commit or rsync) to `/opt/dejis-cloud-infra`; make
   sure `.env` has `POSTGRES_PASSWORD`. Ensure the sequent compose
   `group_add: ["999"]` change is deployed in the same rollout.
2. `install -m 0644 systemd/tmpfiles.d/dejis-cloud-sockets.conf
   /etc/tmpfiles.d/ && systemd-tmpfiles --create
   /etc/tmpfiles.d/dejis-cloud-sockets.conf`; confirm
   `stat -c '%a %u:%g'` → `770 0:999` (postgres) and `770 999:999` (redis).
3. `docker compose config -q && docker compose up -d --remove-orphans`.
4. Verify (from README): unauthenticated `psql -w` fails; password works;
   `SHOW hba_file` → `/etc/postgresql/pg_hba.conf`; `SHOW
   unix_socket_permissions` → `0770`; socket/dir modes `770`; check
   `glitchtip`/`sequent` logs and health; check app endpoints via loopback.
5. Only after loopback bindings are verified: install/enable
   `systemd/system/dejis-docker-firewall.service`.
6. Verify from an external host that 3000/3001/3002/3003/3005 no longer answer
   on the origin IP, and that the Cloudflare Tunnel routes still work.
   If a tunnel public hostname uses `http://localhost:<port>` and fails with the
   IPv4-only loopback bind, change its ingress to `http://127.0.0.1:<port>`
   (GlitchTip's already is); `localhost` can resolve to `::1` first.
7. Confirm the old `$PGDATA/pg_hba.conf` is irrelevant (`SHOW hba_file`), rotate
   the Sentinel DB role password (H6), and keep the new socket perms.

### Verification performed (no host mutation)

- `ruby -ryaml` parse + `docker compose -f - config` on the live host via stdin
  against the real `/opt/dejis-cloud-infra/.env`: exit 0; rendered
  `host_ip: 127.0.0.1`, `published: "3000"`/`"3005"`, digest images,
  `user: 999:999`, `group_add`, `hba_file`, `unix_socket_permissions=0770`,
  read-only pg_hba bind all present.
- `bash -n scripts/harden-docker-firewall.sh`; dry run with a fake `iptables`
  shim confirmed the apply/remove command sequence (v4+v6) and idempotent
  jump handling.
- Read-only prod checks: current hba contains local/loopback `trust`; all roles
  `SCRAM-SHA-256$`; `password_encryption=scram-sha-256`; existing dirs
  `0777`; glitchtip `app:app`; sequent `bun`; DOCKER-USER currently empty;
  sshd effective config already hardened. No containers restarted, no files
  written on the host.

### Rollback

- Auth: remove `-c hba_file=...` (and, if desired, the pg_hba bind /
  `unix_socket_permissions` / `user` lines) and `docker compose up -d
  postgres`; `$PGDATA/pg_hba.conf` still has the old trust rules. Keeping the
  0770 socket/group hardening while rolling back only auth is possible but
  leaves `trust` behind the 0770 gate — still a regression.
- Full: restore the pre-change `docker-compose.yml` + tmpfiles config
  (`systemd-tmpfiles --create`) and `docker compose up -d --remove-orphans`.
- Firewall: `systemctl disable --now dejis-docker-firewall` (its ExecStop, or
  `scripts/harden-docker-firewall.sh remove`, deletes only its own chain and
  jumps); remove the unit file + `systemctl daemon-reload`.

### Residual risk / not done here

- `beszel-agent` still has host networking + `/var/run/docker.sock:ro`
  (host-root-equivalent): needs a socket proxy or removal of Docker stats (M9).
- Root app containers (sentinel-*, bufferflow, postgres entrypoint no longer)
  are not changed in their repos; non-root migration + gid 999 is follow-up.
- `cap_drop`, `read_only`, `no-new-privileges`, memory/PID limits were not
  added in this compose pass — each needs per-service testing (postgres/redis
  entrypoints, GlitchTip uploads, Beszel agent access to `/var/run/docker.sock`).
- Tailnet ingress to published Docker ports remains allowed by the firewall
  (matches UFW); if tailnet ACLs are not tight, that is a separate control.
- Firewall/pg_hba/socket-dir changes are only effective after the lead's host
  rollout above; until then prod still has the audited state.
