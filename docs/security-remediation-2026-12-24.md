# Security remediation report — 2026-12-24

Companion to [`security-audit-2026-12-24.md`](./security-audit-2026-12-24.md).
This records what was changed, how it was verified, and what still needs a human.

## Commits and deploys

| Repo | Commit | Deploy run |
|---|---|---|
| dejis-cloud-infra | `78a4667` security: lock down origin ports, Postgres auth and deploy chain | [51638279536](https://github.com/deji-dd/dejis-cloud-infra/actions/runs/51638279536) ✅ |
| sentinel-v2 | `14230e8` (history rewritten; includes security + Swagger removal) | [51643657867](https://github.com/deji-dd/sentinel-v2/actions/runs/51643657867) ✅ |
| bufferflow | `7d28710` security + `752cf07` Vite 8.3.7 | [51636649697](https://github.com/deji-dd/bufferflow/actions/runs/51636649697) ✅ · [51643720803](https://github.com/deji-dd/bufferflow/actions/runs/51643720803) ✅ |
| sequent | `39dd731` security: require token auth for API and WebSocket | [51636668175](https://github.com/deji-dd/sequent/actions/runs/51636668175) ✅ |

All four deploys completed successfully. Sentinel CI also passed its full
validate/test/build gate. Local validation before push: Sentinel 2265 pass /
7 skip / 0 fail plus typecheck/web/scripts builds; Bufferflow 63 pass; Sequent
52 pass / 1 skip; all types/builds green.

The `production` GitHub Environment in all four repos now requires reviewer
`deji-dd`, is limited to deployments from `main`, and has no bypass. A
successful deployment after that change proves the gate works.

## What was fixed

### Critical

- **Demo-login auth bypass** — route deleted; no registration path remains.
  Tests cover 404 for valid/invalid bodies and absence from `app.routes` in a
  production process. **All 52 existing `user_sessions` were deleted.**
- **Sequent** — every `/api/*` route and `/ws` now requires a shared
  `SEQUENT_API_TOKEN` (hashed timing-safe comparison, fail closed). Bearer for
  API, subprotocol for browser WS. UI has a token gate; no token in the bundle.
  Port bound to loopback; gid 999 added for the Postgres socket.
- **Bufferflow** — `BUFFERFLOW_API_TOKEN` is now required (strong token,
  production refuses to boot without it). Unauthenticated API/WS return
  401/503. Exact-origin CORS only; no query-string token; sessions bound to a
  token fingerprint and capped; public port bound to loopback.
- **Postgres** — tracked `postgres/pg_hba.conf` sets SCRAM-SHA-256 for local
  and loopback TCP, with explicit rejects for other TCP. No `trust` remains.
  Socket dirs and socket files are 0770 and shared via gid 999. Proven:
  passwordless `psql -U postgres` now fails with `fe_sendauth: no password
  supplied`; all containers stayed healthy. Postgres runs as uid 999.
- **Origin exposure** — Beszel, Sentinel, Bufferflow, Sequent and Glitchtip
  all bind 127.0.0.1 only. A new persistent DOCKER-USER default-drop firewall
  (`dejis-docker-firewall.service`) covers IPv4 and IPv6 for future accidents.
  From the internet ports 3000–3003/3005/8090 no longer connect.

### High

- **Guild routes** — all 14 previously unguarded `/:guildId/*` handlers now
  require a guild admin (401 no session / 403 non-admin). By-id updates/deletes
  are scoped to both guild and row, closing cross-guild IDOR. Verification-log
  PII and monitoring/reaction-role/faction-mapping config are protected.
- **Battlestats ledger** — child-plugin admin guard added; unauth 401. The
  sibling ledgers keep their previous auth.
- **Bot-only Discord-identity routes** — now require
  `X-Internal-Bot-Token` (env `BOT_INTERNAL_TOKEN`, timing-safe). All bot call
  sites send it. Caller-supplied `discordUserId` is no longer a credential.
- **War WebSocket** — unauthenticated connections close with 4401 before any
  subscription/snapshot. Broadcasts are scoped to the authenticated faction.
- **Pond** — feature removed at your request (routes, mount and tests deleted;
  data tables retained). No `/pond/*` handler exists.
- **Leaked database password** — `sentinel_user` password rotated; live
  Sentinel envs (`/opt/sentinel-v2/.env.production` + local ignored copies)
  contain the new value. The rest of the leaked credential remains in git
  history — see "Still needs a human".
- **R2 keys** — still pending your Cloudflare rotation (see below).

### Medium / prevention

- OAuth state is HMAC-signed, 10-minute TTL, nonce-bound to an HttpOnly
  path-scoped cookie; redirects allowlisted.
- Discord access token moved from JS-readable `discord_meta` into a host-only
  HttpOnly cookie; `discord_meta` now carries avatar only; logout clears both.
- CORS exact-origin allowlist (no more subdomain-suffix trust); CSRF Origin
  checks on cookie-authenticated guild and elims mutations; merc receipt
  control now needs a 30-day scoped capability or admin session.
- Target-finder `satf_` tokens now carry an enforced 30-day expiry. Existing
  old-format tokens are invalid → users re-authenticate once.
- Anonymous rosters no longer expose Discord IDs; `fresh=true` ignored for
  anonymous callers.
- Swagger is dev/test only; production needs `SWAGGER_ENABLED=true` (put
  behind Access if ever enabled).
- Postgres image/auth pins; all five base images pinned by digest; required
  password (no `:-postgres`); default Redis socket perms 0770.
- All GitHub Actions pinned to commit SHAs; top-level least privilege;
  per-repo deploy concurrency; 20/30-minute timeouts; pinned ed25519 host key
  (`StrictHostKeyChecking=yes`); immutable `sha-<short>` app image tags in the
  deploy; `.env*` excluded from the tar and `--no-same-owner`.
- SSH: password authentication off, root key-only, X11 forwarding off. A
  tracked copy lives at `systemd/ssh/00-dejis-hardening.conf`.
- Server env files chmod 600 (including the old `.env.production.bak-*`).

## How it was verified live (2026-12-24 ~18:00 UTC)

- Direct public IP on 3000–3003, 3005, 8090 → no connection; Cloudflare
  hostnames still 200. All containers healthy (no `unhealthy`).
- Postgres `show hba_file` → `/etc/postgresql/pg_hba.conf`;
  `unix_socket_permissions` → `0770`; dirs/sockets `770`;
  passwordless admin connect fails, password connect works.
- Sentinel, no session:
  - `POST /v2/auth/demo-login` → 404
  - `/pond/*` → 404
  - `/swagger` + `/swagger/json` → 404
  - `/v2/guilds/<real id>/verification-logs` → 401
  - `/v2/system/battlestats-ledger/*` → 401; `/v2/system/keys` → 401
  - `/users` now returns only `id,name,tornId,tornName` (no Discord fields)
  - war WebSocket closed `4401 Authentication required`, zero messages
  - `user_sessions` count → 0
- Bufferflow: `/api/auth/status` `{required:true,configured:true}`; unauth
  `/api/config` 401, Bearer 200; evil Origin gets no ACAO; query token 401.
- Sequent: `/api/workflows` 401 without token, 200 with Bearer; query token
  401; root UI 200.
- Post-fix unauthenticated GET sweep of the 247-path spec: remaining 200s are
  intentional public game/script/roster/capital/calendar/territory data.
  Guild, ledger and admin surfaces are 401/403.
- DOCKER-USER → `DEJIS-DOCKER-INGRESS` jump present in iptables and ip6tables;
  unit active.

## Tokens you need

New per-app credentials were generated and written only to gitignored env
files (server and local) and to one private file, mode 600:

```
/Users/mac/.config/dejis-cloud-remediation-tokens-2026-12-24.txt
```

It contains `BUFFERFLOW_API_TOKEN`, `SEQUENT_API_TOKEN`,
`BOT_INTERNAL_TOKEN`. Enter the Bufferflow/Sequent tokens in their UI prompt
(the UIs use localStorage). Do not paste them into issues/chat. The server
copies are in `/opt/bufferflow/.env`, `/opt/sequent/.env`, and
`/opt/sentinel-v2/.env.production`.

Behaviour changes for users: **everyone must log in to Sentinel again** (all
sessions deleted). Old target-finder `satf_` tokens are rejected; re-enrol.
Bufferflow URLs with `?token=` no longer work; refresh the app. Sequent now
asks for its token. Swagger is 404 in prod unless `SWAGGER_ENABLED=true`.

## Cleanup performed after the first report

- **Sentinel history rewritten** with `git filter-repo` and force-pushed. The
  old DB password no longer appears in any reachable commit (verified across
  all history); local reflogs/objects were pruned. The old `5f829d8` SHA is
  gone from `main`; GitHub may retain unreachable objects by direct SHA until
  its GC — the old password is invalid regardless.
- **Swagger fully removed** — plugin, dependency, domain-filter middleware,
  tests and startup log deleted; `14230e8` deployed. `/swagger` and
  `/swagger/json` now return 404 at origin and through Cloudflare.
- **Bufferflow Vite upgraded** 8.2.2 → 8.3.7; `bun typecheck`, `fmt`, 63 tests
  and build passed. **Dependabot open alerts: 0**.
- **Bufferflow DB password rotated** and local/server env updated; container
  healthy and token-authenticated config returns 200.
- **Shared Redis password rotated** in both the infra and Sentinel env files;
  Redis and Sentinel recreated with the new value; `redis-cli` PING → PONG,
  API health 200, no NOAUTH/WRONGPASS logs.
- **9 stale root sessions terminated** (`who` now empty); 5 R2 `rclone` history
  lines removed from `/root/.bash_history`.
- **R2 API token rolled in Cloudflare** through the logged-in dashboard: the
  `dejis-cloud-backup-api-token` (user token, bucket `dejis-cloud-backups`,
  Object Read & Write) got new Token/Access Key/Secret values; old values are
  invalid. `/root/.config/rclone/rclone.conf` was updated with the new
  Access Key ID + Secret (mode 600) and `rclone lsd r2:dejis-cloud-backups`
  plus a write/read/delete round-trip succeeded. The unrelated Workers Builds
  token was not touched.
- **All services are on immutable image tags** (`sentinel sha-14230e8`,
  `bufferflow sha-752cf07`, `sequent sha-39dd731`); the current tags are also
  pinned in the server env files so a manual `docker compose up` does not roll
  back to a stale local `:latest`. (After a future deploy, use the workflow or
  the new tag explicitly.)
- `production` GitHub Environments now have required reviewer `deji-dd` and
  main-only deployment policy. Both cleanup deploys were approved through that
  gate.

## Still needs a human

1. **Cloudflare Access — not required** per your update: cloud/bull/sentry
   have built-in auth; dashboard is public with Discord OAuth and our
   guild/admin authorization checks; Bufferflow/Sequent are public showcases
   and their *control APIs* now require tokens. No Access policy was applied.
2. **Remaining reused secrets** — Bufferflow DB and Redis were rotated.
   External keys (TORN_API_KEY, FF_SCOUTER_KEY, KLIPY_API_KEY, etc.) need
   provider dashboards. `ENCRYPTION_KEY` / `API_KEY_HASH_PEPPER` were
   deliberately not rotated: per the runbook that orphans every stored
   encrypted API key / hash and forces re-enrolment.
3. **Tailscale** — the four repos still share `tag:ci`, deploy still uses root,
   and tailnet-allow-all lets any tailnet device reach every local port. This
   needs Tailscale admin ACL changes and a non-root deploy user. Stale sessions
   are now closed.
4. Not changed / accepted residual: beszel-agent host network + docker.sock;
   root containers without cap_drop/no-new-privileges; parent-domain Sentinel
   session cookie; no rate limiting on auth; anonymous Torn names remain in
   rosters; `/v2/subversive/dibs/active` remains public game data.

## Housekeeping

- Pre-existing local sentinel-v2 `.gitignore` edit was left uncommitted.
- Temporary working copies under the repo were removed before deploy so they
  did not land in the server tar.
- Sentinel DB password was rotated before the SCRAM cutover and both local
  ignored env copies were updated; the old value is no longer accepted.
