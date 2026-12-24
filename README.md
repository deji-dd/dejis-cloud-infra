# dejis-cloud-infra

Cloud infrastructure configuration and automated deployment pipeline for `dejis-cloud`.

## Overview

This repository manages containerized services running on the `dejis-cloud` instance, featuring:

- **PostgreSQL via IPC**: Runs `postgres:18` (digest-pinned) with TCP disabled (`listen_addresses=''`). All database communication occurs strictly over Unix Domain Sockets mounted at `/var/run/postgres-sockets` on the host. Local and loopback connections require **SCRAM-SHA-256** (`postgres/pg_hba.conf`); the socket is `0770` owned by gid `999`.
- **Redis via IPC**: Runs `redis:latest` (Redis 8, digest-pinned) with TCP disabled (`--port 0`) and AOF persistence. All cache and key-value traffic goes over the Unix socket at `/var/run/redis-sockets/redis.sock` (mode `0770`, gid `999`) and requires `AUTH` using `REDIS_PASSWORD` from `.env`.
- **Beszel Monitoring**: Runs `henrygd/beszel:latest` (central dashboard on **loopback** `127.0.0.1:${BESZEL_PORT}`, `3000` in prod) and `henrygd/beszel-agent:latest` (lightweight host and Docker metrics agent connected via IPC Unix socket). Both images are digest-pinned.
- **No public origin listeners**: Every published port in this repo is bound to `127.0.0.1`; public access goes only through Cloudflare Tunnel. A persistent `DOCKER-USER` default-drop script (`scripts/harden-docker-firewall.sh`) adds defence in depth against a future accidental `0.0.0.0` publish.
- **Keyless CI/CD Deployment**: Automated GitHub Actions workflow that connects via Tailscale OAuth and executes deployments over **Tailscale SSH** (no static private SSH keys).
- **Verified Cloudflare R2 Backups**: Daily automated backup that dumps PostgreSQL and snapshots Redis, verifies each uploaded archive by MD5 before promotion, then rotates both under a GFS scheme (7 daily / 4 weekly / 12 monthly) in R2. Redis uses a separate `redis/` prefix tree so the two services never skew each other's tripwire or retention. The legacy Tailscale-SSH-to-GCP path has been retired; R2 is the sole destination.

---

## Services in Docker Compose

All instance services run as separate, isolated containers orchestrated through a single `docker-compose.yml`. Base images are pinned by manifest-list digest (the original tag is kept in a comment beside each `image:` line); re-pin deliberately when upgrading.

| Service | Image | Purpose | Network / Access |
| :--- | :--- | :--- | :--- |
| `postgres` | `postgres:18` (digest-pinned) | Primary database | IPC only via `/var/run/postgres-sockets` (TCP disabled); SCRAM-SHA-256 auth; socket `0770` gid `999`; runs as uid/gid `999` |
| `redis` | `redis:latest` (digest-pinned) | In-memory cache & key-value store | IPC only via `/var/run/redis-sockets/redis.sock` (TCP disabled, password required); socket `0770` gid `999` |
| `beszel` | `henrygd/beszel:latest` (digest-pinned) | Monitoring Web UI & Hub | Loopback `127.0.0.1:${BESZEL_PORT:-8090}` (`3000` in prod `.env`); public via Cloudflare Tunnel `cloud.ayodeji.name.ng` |
| `beszel-agent` | `henrygd/beszel-agent:latest` | Metrics & Docker stats collector | `network_mode: host`, communicates with hub via IPC socket |
| `glitchtip` | `glitchtip/glitchtip:6` | Error tracking (Sentry-compatible) for all services | Loopback `127.0.0.1:3005` only; public via Cloudflare Tunnel at `sentry.ayodeji.name.ng` |

---

## Security hardening (audit 2026-12-24)

This repo carries the infrastructure side of the audit fixes:

| Audit item | Change |
| :--- | :--- |
| C4 — Postgres `trust` local auth + 0777 socket dirs | Tracked [`postgres/pg_hba.conf`](postgres/pg_hba.conf) (SCRAM-SHA-256 only), `hba_file` override, `unix_socket_permissions=0770`, postgres runs non-root `999:999`; socket dirs `0770` in [`systemd/tmpfiles.d/dejis-cloud-sockets.conf`](systemd/tmpfiles.d/dejis-cloud-sockets.conf); Redis `--unixsocketperm 0770`; non-root clients get `group_add: ["999"]`. |
| C5 — app ports public on the origin IP | `beszel` host port bound to `127.0.0.1:${BESZEL_PORT}` (glitchtip was already loopback). App repos bind their own ports to loopback. [`scripts/harden-docker-firewall.sh`](scripts/harden-docker-firewall.sh) + [`systemd/system/dejis-docker-firewall.service`](systemd/system/dejis-docker-firewall.service) add a persistent `DOCKER-USER` default-drop for non-loopback/non-tailnet ingress. |
| M9 — mutable images / root containers | All five base images pinned by manifest-list digest; postgres runs as uid/gid `999`; glitchtip (upstream `app:app`, 5000) joins gid `999` for the socket. `beszel-agent` still mounts `docker.sock` + host network (documented residual). |
| M11 — `POSTGRES_PASSWORD` fallback | `${POSTGRES_PASSWORD:?…}` — compose refuses to start without it. |
| M8 — SSH | Tracked dropin [`systemd/ssh/00-dejis-hardening.conf`](systemd/ssh/00-dejis-hardening.conf); applied manually on the host 2026-12-24 (the deploy workflow does not manage it). |

### PostgreSQL authentication & socket permissions

**What changed**

- [`postgres/pg_hba.conf`](postgres/pg_hba.conf) is mounted read-only at `/etc/postgresql/pg_hba.conf` and selected with `-c hba_file=/etc/postgresql/pg_hba.conf`. It allows `scram-sha-256` for `local` (Unix socket) and `127.0.0.1/32` / `::1/128` only; non-loopback TCP is explicitly `reject`ed. No `trust`, no `peer`.
- `unix_socket_permissions=0770`: the socket is `postgres:postgres` mode `0770`. PostgreSQL `chmod`s the socket itself after `bind()` (see `Setup_AF_UNIX`), so the container umask does not change it.
- Postgres runs as `user: "999:999"` instead of root, and the host socket dir is `root:999` `0770`. This matters: postgres:18's `docker-entrypoint.sh` runs `chmod 03775 /run/postgresql` whenever it starts as root **or owns the directory**. Running as uid 999 against a root:999 dir makes that chmod fail harmlessly, so the `0770` mode survives container restarts; tmpfiles was changed to `root:999` to match.
- On a fresh cluster, `POSTGRES_INITDB_ARGS=--auth-local=scram-sha-256 --auth-host=scram-sha-256` makes the initdb-written `$PGDATA/pg_hba.conf` SCRAM-only too. (It is ignored while `hba_file` points at the tracked file, but this avoids trust-by-default if the override is ever dropped.)
- `POSTGRES_PASSWORD` is now required (`${POSTGRES_PASSWORD:?…}`) — no `:-postgres` fallback.

**The running cluster's old `pg_hba.conf` is not edited — it becomes ignored.** The existing trust rules live in `$PGDATA/pg_hba.conf` (`/var/lib/postgresql/18/docker/pg_hba.conf` inside the container). With `hba_file` pointing elsewhere, that file is no longer consulted. A restart/recreate of the `postgres` container is required for the new `-c` flag to take effect; `pg_reload_conf()` alone is **not** enough on the first rollout because `hba_file` is a startup parameter. Once the flag is in place, changes to the tracked file are visible inside the container immediately (read-only bind mount) and can be applied with `docker kill -s HUP postgres` or `docker compose restart postgres`.

All prod roles already store `SCRAM-SHA-256` verifiers (verified: `postgres`, `sentinel_user`, `bufferflow_user`, `sequent_user`, `glitchtip`; `password_encryption=scram-sha-256`, the PG18 default), so no password migration is needed. Clients must actually send the password:

- App containers: their existing `DATABASE_URL` / `POSTGRES_PASSWORD` credentials already do.
- Backup scripts: already pass `-e PGPASSWORD=...`.
- Ad-hoc `psql`/`pg_dump` via `docker exec`: **must** pass `PGPASSWORD` now (commands below do).
- CI's "Enable pg_stat_statements" step must send `PGPASSWORD`; the CI workflow was updated for that.

**Non-root socket access (`group_add: "999"`).** The Postgres socket is `0770 999:999`, so a container whose process is not root needs supplementary gid 999 to traverse `/var/run/postgresql` and connect. On prod:

| Container | User | Needs `group_add: ["999"]`? |
| :--- | :--- | :--- |
| `glitchtip` (this repo) | `app:app` (5000) | Yes — added in `docker-compose.yml` |
| `sequent` (sequent repo) | `bun` (1000) | Yes — must be added to `sequent/docker-compose.yml` and deployed with this change |
| `sentinel-api`, `sentinel-bot`, `sentinel-worker`, `bufferflow` | root today | Not required (root bypasses DAC), but they should be moved off root over time |
| `postgres` itself | `postgres` (999) | n/a (owns the socket) |

Any non-root container that mounts `/var/run/redis-sockets` also needs gid 999. **Deploy order matters:** if the Postgres change lands before `sequent`'s `group_add`, sequent's DB calls fail with `EACCES` on the socket. Apply the sequent compose change first or in the same rollout.

**Rollout on the running host** (lead applies; run as root from `/opt/dejis-cloud-infra` after syncing this repo):

```bash
cd /opt/dejis-cloud-infra

# 1. Install + apply the socket-dir tmpfiles config (postgres root:999 0770, redis 999:999 0770).
install -m 0644 systemd/tmpfiles.d/dejis-cloud-sockets.conf /etc/tmpfiles.d/dejis-cloud-sockets.conf
systemd-tmpfiles --create /etc/tmpfiles.d/dejis-cloud-sockets.conf
stat -c '%a %u:%g %n' /var/run/postgres-sockets /var/run/redis-sockets
# expect: 770 0:999 /var/run/postgres-sockets ; 770 999:999 /var/run/redis-sockets

# 2. Ensure the non-root socket consumers are ready (sequent compose group_add: "999"),
#    then recreate the changed containers. A plain `up -d` only recreates changed services.
docker compose config -q
docker compose up -d --remove-orphans

# 3. Verify auth + permissions. The unauthenticated call MUST fail now:
docker exec postgres psql -U postgres -w -tAc 'select 1'   # expect "no password supplied" / SCRAM failure
docker exec postgres sh -c 'PGPASSWORD="$POSTGRES_PASSWORD" psql -U postgres -tAc "select current_user"'
docker exec postgres sh -c 'PGPASSWORD="$POSTGRES_PASSWORD" psql -U postgres -tAc "show hba_file; show unix_socket_permissions;"'
docker exec postgres stat -c '%a %U:%G %n' /var/run/postgresql /var/run/postgresql/.s.PGSQL.5432
# expect inside the container: dir 770 root:postgres, socket 770 postgres:postgres
docker compose logs --tail=50 postgres glitchtip
docker logs --tail=50 sequent
```

If `stat` still reports the Postgres socket dir as `775` or `3775`, the container is still running as root (or the dir was owned by 999): re-run `systemd-tmpfiles --create` and `docker compose up -d postgres`.

**Rollback** (emergency only — restoring trust re-opens passwordless superuser to every container that mounts the socket):

```bash
# Fast auth rollback: remove `-c hba_file=...` from the postgres command in docker-compose.yml
# (and optionally the pg_hba bind, unix_socket_permissions / user lines), then:
docker compose up -d postgres
# The untouched $PGDATA/pg_hba.conf still contains the old trust rules.

# Full rollback: also restore the previous tmpfiles config + socket dir modes and compose file,
# then `systemd-tmpfiles --create` and `docker compose up -d --remove-orphans`.
```

Restoring trust is a security regression. Rotate the Sentinel DB role password after the auth change regardless (H6), and prefer fixing a broken client's password over rolling back auth.

### Host firewall: DOCKER-USER default drop

UFW is active and default-deny, but Docker's own ACCEPT rules run ahead of it, so published ports bypass UFW. After the loopback bindings are deployed, add defence in depth:

```bash
cd /opt/dejis-cloud-infra   # as root
install -m 0644 systemd/system/dejis-docker-firewall.service /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now dejis-docker-firewall.service
systemctl status dejis-docker-firewall.service --no-pager
iptables -S DOCKER-USER; ip6tables -S DOCKER-USER
```

It creates `DEJIS-DOCKER-INGRESS` and jumps to it first from `DOCKER-USER` (IPv4 + IPv6): established flows, `lo`, `tailscale0`, `docker0` and `br-+` RETURN; everything else entering via the public interface is DROPped. Container egress is unaffected. The Cloudflare Tunnel (host `127.0.0.1`) and tailnet access keep working; tailnet ingress is deliberately allowed to match UFW. Apply it **after** the loopback bindings are live, otherwise it blocks legitimate direct-IP access you still need during the rollout.

One thing to check after the loopback rebinds: the audit found most tunnel public hostnames pointed at `http://localhost:<port>`, and `localhost` may resolve to `::1` first while the new Docker bind is IPv4-only (`127.0.0.1`). Go's dialer normally falls back to `127.0.0.1`, but setting the tunnel ingress to `http://127.0.0.1:<port>` (as GlitchTip already is) removes the ambiguity.

Do **not** run `iptables -F DOCKER-USER` (it may hold other rules); `scripts/harden-docker-firewall.sh remove` deletes only its own chain and jumps, and `systemctl disable --now dejis-docker-firewall` is the rollback. Re-run `apply` after any manual iptables reset or Docker network rework.

### SSH

`systemd/ssh/00-dejis-hardening.conf` is the tracked copy of the dropin applied on dejis-cloud on 2026-12-24 (`PermitRootLogin prohibit-password`, `PasswordAuthentication no`, `KbdInteractiveAuthentication no`, `X11Forwarding no`). The deploy workflow does not manage it; install with `install -D -m 0644 systemd/ssh/00-dejis-hardening.conf /etc/ssh/sshd_config.d/00-dejis-hardening.conf`, then `sshd -t && systemctl reload ssh`. `AllowTcpForwarding` stays enabled on purpose so `ssh -L` remains a break-glass path to loopback-only admin UIs. Tailscale SSH is governed separately by the tailnet ACL.

### Residuals deliberately not changed here

- `beszel-agent` still has `network_mode: host` and mounts `/var/run/docker.sock:ro` (host-root-equivalent). Replacing it with a least-privilege socket proxy or removing Docker stats is a separate change.
- App containers that currently run as root are not switched in this repo; switching them means adding `group_add: ["999"]` for the sockets.
- `cloudflared` tunnel ingress and Cloudflare Access policies are managed in the Cloudflare dashboard, not here.
- Digest pins still need a deliberate manual re-pin when upgrading (comments in `docker-compose.yml` say how).

---

## PostgreSQL Tuning

The `postgres` service passes explicit `-c` flags rather than relying on image defaults (`shared_buffers=128MB`, `work_mem=4MB`, `maintenance_work_mem=64MB`), which are sized for a generic container.

| Setting | Default here | Why |
| :--- | :--- | :--- |
| `shared_buffers` | `512MB` | Image default (128MB) forces repeated scans of hot tables to disk. |
| `effective_cache_size` | `2GB` | Planner hint only — allocates nothing. Lets the planner prefer index scans over seq scans. |
| `work_mem` | `16MB` | The ledger reconciliation sweeps sort and hash-join `personal_logs`; 4MB spills to disk. |
| `maintenance_work_mem` | `128MB` | Speeds up `VACUUM` and `CREATE INDEX`. |
| `random_page_cost` | `1.1` | Storage is SSD; the default `4.0` assumes spinning rust and discourages index use. |
| `effective_io_concurrency` | `200` | SSD-appropriate read-ahead for bitmap heap scans. |

### Sizing these to the host

The defaults above assume a **~4GB instance**. Confirm with `free -h` on `dejis-cloud` and adjust in `.env` (picked up via `${VAR:-default}` — no compose edit needed):

```bash
POSTGRES_SHARED_BUFFERS=1GB          # ~25% of RAM
POSTGRES_EFFECTIVE_CACHE_SIZE=3GB    # ~50-75% of RAM
```

**Do not set `shared_buffers` above ~25% of host RAM.** The host also runs the three `sentinel-*` containers plus Beszel, and an oversized buffer pool will OOM the instance rather than speed it up.

After changing values:

```bash
docker compose up -d postgres        # recreate to apply
docker compose logs --tail=20 postgres
```

Verify the settings actually took effect:

```bash
docker compose exec -T postgres sh -c 'PGPASSWORD="$POSTGRES_PASSWORD" psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" \
  -c "SHOW shared_buffers;" -c "SHOW effective_cache_size;" -c "SHOW work_mem;"'
```

`psql` over the local socket now needs a password (SCRAM-SHA-256); the `POSTGRES_*` variables are already in the container environment, so no secret is passed on the host command line.

---

## Redis

Redis is TCP-disabled (`--port 0`) and reachable only through the Unix socket bind-mounted at `/var/run/redis-sockets/redis.sock` on the host. AOF persistence is enabled (`--appendonly yes`) so data survives restarts in the `redis_data` volume.

`redis:latest` is currently pinned by digest (still Redis 8): unlike PostgreSQL, Redis major upgrades keep RDB/AOF files backward-compatible, so there is no destructive data migration. PostgreSQL stays pinned at `postgres:18` for the opposite reason.

The socket is `--unixsocketperm 0770`, owned by `redis:redis` (uid/gid 999): only containers running as root or with supplementary gid 999 (`group_add: ["999"]`) can connect. The socket directory is likewise `0770` (see below). `requirepass` stays enabled as defense-in-depth, so clients must still authenticate — use `REDISCLI_AUTH` to avoid exposing the password on the command line. The password lives only in the gitignored `.env` as `REDIS_PASSWORD`, and compose refuses to start Redis if it is unset.

```bash
# From the host
REDISCLI_AUTH="$REDIS_PASSWORD" redis-cli -s /var/run/redis-sockets/redis.sock ping

# From inside the redis container (REDISCLI_AUTH is already injected by compose)
docker exec redis redis-cli -s /var/run/redis/redis.sock ping
```

After changing the password, sync it and redeploy:

```bash
./scripts/sync-env.sh
docker compose up -d redis
```

### Memory cap

`--maxmemory` is set to `512mb` by default (`${REDIS_MAXMEMORY:-...}` override). That figure is based on measured headroom on `dejis-cloud`: 3.8 GiB total RAM, ~1.8 GiB available, with postgres using ~1.06 GiB, the `sentinel-*` containers ~290 MiB and everything else ~160 MiB. Capping Redis at ~13% of host RAM leaves ~1.3 GiB available. Policy is `noeviction`, so a full queue returns write errors rather than silently dropping jobs. Note that `maxmemory` limits the *dataset*, not total process RSS — fragmentation, client buffers and AOF-rewrite buffers can push actual usage higher.

Verify the cap and current usage:

```bash
docker exec redis redis-cli -s /var/run/redis/redis.sock config get maxmemory
docker exec redis redis-cli -s /var/run/redis/redis.sock info memory | grep -E 'used_memory_human|maxmemory_human'
```

### Backups

`scripts/backup-to-r2.sh` now also takes a consistent Redis snapshot with `redis-cli --rdb` over the Unix socket (non-blocking), gzips it, and runs it through the same MD5 verification, `.partial` → promotion, GFS rotation and size-tripwire pipeline as the Postgres dump — under `redis/daily/`, `redis/weekly/` and `redis/monthly/` so the two services don't share retention slots. Redis is skipped cleanly if its container isn't running.

#### Size tripwire and re-baselining

Before uploading, the script aborts if the new Postgres dump (or Redis snapshot) is less than 50% of the size of the newest object in its `daily/` prefix. That is normally the right call — a sudden shrink can mean a broken dump. If the shrink is intentional (for example, a large table was dropped on purpose), verify the dump is what you expect, then accept it as the new baseline once:

```bash
bash /opt/dejis-cloud-infra/scripts/backup-to-r2.sh --rebaseline
```

That run uploads and verifies the smaller archive as usual; once promoted it becomes the newest daily object, so subsequent scheduled runs compare against it. The flag is a one-off CLI argument — do **not** put it in cron or `.env`. It applies to both the Postgres and Redis tripwires for that run.

#### Hourly Sentinel capital money-state backup

The nightly cluster dump covers everything, but only once a day. `scripts/backup-capital-ledger-to-r2.sh` adds an hourly table-subset dump of the fund's "who owns what, and why" state to `capital-ledger/hourly/` in the same R2 bucket, with its own retention (default `R2_KEEP_LEDGER_HOURLY=720`, i.e. ~30 days) and the same MD5-verified `.partial` → promote → prune flow and size tripwire. Cron runs it at five minutes past each hour:

```cron
5 * * * * bash /opt/dejis-cloud-infra/scripts/backup-capital-ledger-to-r2.sh >> /var/log/capital-ledger-backup.log 2>&1
```

Tables in the subset: `capital_books`, `capital_book_configs`, `capital_investors`, `capital_investor_contacts`, `capital_investments`, `capital_transactions`, `capital_positions`, `capital_orders`, `capital_fills`, `capital_order_outcomes`, `capital_payout_obligations`, `capital_withdrawal_requests`, `capital_withdrawal_quotes`, `capital_payment_intents`, `capital_reconciliation_issues`, `capital_audit_log`, `capital_access`, `capital_alert_subscriptions`, `capital_alert_delivery`, plus the `worker_state` rows whose `worker_id` starts with `capital:` (engine/payment/reconciliation cursors and alert cooldowns). `worker_state` data is filtered in the `pg_dump` stream so schema and data come from one consistent snapshot and other workers' state is excluded. The script refuses a dump that is missing a table's `COPY` block or has no `capital:*` worker rows.

If the intentional ledger shrink needs accepting, verify the dump and run the script once with `--rebaseline`, exactly like the main backup:

```bash
bash /opt/dejis-cloud-infra/scripts/backup-capital-ledger-to-r2.sh --rebaseline
```

#### Backup alerts

Set `DISCORD_WEBHOOK_URL` in the gitignored `.env` and run `./scripts/sync-env.sh` to make it available on the host. Both backup scripts post Discord **embeds** (shared helpers in `scripts/lib/backup-common.sh`): green on completion with archive names, row counts, and a size-check field; red on failure with the stage that failed, exit code, and reason (including failures caught by `set -e` such as a dropped database connection). Sizes are rendered both as comma-separated bytes and scaled binary units, e.g. `124.17 MiB (130,204,917 bytes)`. Embeds need `jq` on the host (installed) plus `curl`.

The nightly cluster backup alerts on every success and failure. The hourly capital-ledger backup alerts on every failure and posts its success embed only on the first successful run of each UTC day (detected by counting today's promoted archive names in the hourly prefix), so one success lands per day instead of 24 and a failed first run still gets confirmed by the next success. Alerting is best-effort: a missing webhook, `jq`/`curl`, network error, or non-2xx response only logs a warning and never changes the backup's exit status. The webhook URL itself is never printed. If the variable is unset, the script logs that notifications were skipped.

Restore a snapshot by downloading the object, decompressing it, and placing it in the `redis_data` volume as `dump.rdb` before starting Redis (with AOF enabled, the AOF will take precedence — remove/rename `appendonlydir` if restoring a standalone RDB).

### Socket directories survive reboots

`/var/run` is tmpfs, so both socket directories vanish on reboot; Docker would otherwise recreate them root-owned with `0755`, breaking both services. [`systemd/tmpfiles.d/dejis-cloud-sockets.conf`](systemd/tmpfiles.d/dejis-cloud-sockets.conf) is installed to `/etc/tmpfiles.d/` on every deploy and applied with `systemd-tmpfiles --create`, so the directories are recreated at each boot with mode `0770`:

| Directory | Owner | Mode | Used by |
| :--- | :--- | :--- | :--- |
| `/var/run/postgres-sockets` | `root:999` | `0770` | postgres (uid 999, gid 999); clients need gid 999 |
| `/var/run/redis-sockets` | `999:999` | `0770` | redis (uid/gid 999); clients need gid 999 |

The Postgres directory is deliberately **not** owned by uid 999: postgres:18's `docker-entrypoint.sh` runs `chmod 03775 /run/postgresql` whenever it starts as root or owns the directory. Running the server as uid 999 against a root:999 dir makes that chmod fail harmlessly, so the `0770` mode survives restarts. The deploy workflow's "Setup Server Directories" step must use the same owners/modes (`0:999` for Postgres, `999:999` for Redis); the tmpfiles step runs after it and is the final word at deploy time.

---

## Beszel Monitoring Setup

1. **Deploy Containers**:
   Push to `main` or deploy locally. The `beszel` hub container listens on loopback `127.0.0.1:${BESZEL_PORT:-8090}` (`BESZEL_PORT=3000` in the prod `.env`; the default `8090` only applies if `.env` does not override it).
2. **Create Admin Account**:
   Open <https://cloud.ayodeji.name.ng> (Cloudflare Tunnel → `http://127.0.0.1:3000`), or for a direct local view bind it over SSH: `ssh -L 3000:127.0.0.1:3000 root@dejis-cloud` then open `http://127.0.0.1:3000`. The old direct `http://<host>:8090` origin-IP route is gone by design (C5).
3. **Add System**:
   - Click **Add System** in the Beszel dashboard.
   - For **Host / IP**, enter `/beszel_socket/beszel.sock` (or your host IP).
   - Copy the generated **Public Key** (`ssh-ed25519 AAA...`).
4. **Configure Agent Key**:
   - Add the key to your `.env`:
     ```bash
     BESZEL_AGENT_KEY="ssh-ed25519 AAA..."
     ```
   - Sync the updated `.env` to the server:
     ```bash
     ./scripts/sync-env.sh
     ```
   - Run `docker compose up -d` on the server (or trigger CI/CD), and the agent will immediately begin reporting metrics and Docker stats.

---

## GlitchTip Setup

Self-hosted error tracking at <https://sentry.ayodeji.name.ng> (clients send the Sentry protocol; GlitchTip is the self-hostable implementation). All-in-one web+worker container backed by the shared Postgres cluster over the IPC socket — no separate database container, and `glitchtip_db` is covered by the `pg_dumpall` R2 backups automatically. Valkey is disabled (`VALKEY_URL=""`), so GlitchTip uses Postgres for its task queue/cache and stays off the shared Redis carrying the sentinel queues.

One-time provisioning (database/role in the shared cluster; password from `.env`):

```bash
set -a; . ./.env; set +a
docker exec -e PGPASSWORD="$POSTGRES_PASSWORD" postgres psql -U postgres -v ON_ERROR_STOP=1 \
  -c "CREATE ROLE glitchtip LOGIN PASSWORD '$GLITCHTIP_DB_PASSWORD';" \
  -c "CREATE DATABASE glitchtip_db OWNER glitchtip;"
```

`psql` needs SCRAM credentials now; `PGPASSWORD` is passed as an environment variable (not in the SQL/URL). The same applies to any ad-hoc `docker exec postgres psql/pg_dump` command in this README. Note GlitchTip's container runs as `app:app` (uid/gid 5000), which is why `docker-compose.yml` gives it `group_add: ["999"]` for the `0770` Postgres socket.

Secrets live in the gitignored `.env` (`GLITCHTIP_SECRET_KEY`, `GLITCHTIP_DB_PASSWORD` — generate with `openssl rand -hex 32`/`16`). Mail defaults to `consolemail://` (messages print to the container log) until `GLITCHTIP_EMAIL_URL` holds a real SMTP URL matching `GLITCHTIP_DEFAULT_FROM_EMAIL`; sync with `./scripts/sync-env.sh` and `docker compose up -d glitchtip` to apply. Resend (the same account/domain as portfolio-v2, `ayodeji.name.ng`): `smtp+tls://resend:<API_KEY>@smtp.resend.com:587` with a sending-access API key for this project, and `sentry@ayodeji.name.ng` as the from address. The `smtp+tls` scheme matters: django-environ maps plain `smtp://` to no TLS at all, so `smtp://…@smtp.resend.com:465` deadlocks the notification task forever (port 465 is implicit TLS; `smtp+ssl://…:465` is the implicit-TLS spelling). Public self-registration is disabled (`ENABLE_USER_REGISTRATION=False`) — the first account created at the site is the admin.

Public route (one manual step, like the other subdomains): Cloudflare Zero Trust → tunnel → Public Hostname `sentry.ayodeji.name.ng` → `http://127.0.0.1:3005`.

Clients then use the project DSN (`https://<key>@sentry.ayodeji.name.ng/<project-id>`) — e.g. Sentinel's `SENTRY_DSN` in its `.env.production`. Retention is capped at 30 days (`GLITCHTIP_*_RETENTION_DAYS=30`) to bound disk on this host.

## Repository Structure

```text
├── .github/workflows/
│   └── deploy.yml         # CI/CD deployment pipeline via Tailscale SSH
├── scripts/
│   ├── backup-to-r2.sh    # Postgres + Redis backups -> Cloudflare R2, MD5-verified, GFS rotation
│   ├── backup-capital-ledger-to-r2.sh  # Hourly capital money-state table subset -> R2
│   ├── harden-docker-firewall.sh  # Persistent DOCKER-USER default-drop (non-loopback/non-tailnet ingress)
│   ├── lib/backup-common.sh  # Shared human-size formatting + Discord embed alerts
│   └── sync-env.sh        # Secure local-to-server .env sync script
├── postgres/
│   └── pg_hba.conf        # Tracked SCRAM-SHA-256-only auth rules (hba_file)
├── systemd/
│   ├── ssh/00-dejis-hardening.conf  # Tracked sshd dropin (manual install)
│   ├── system/
│   │   └── dejis-docker-firewall.service  # Boot-time DOCKER-USER apply
│   └── tmpfiles.d/dejis-cloud-sockets.conf  # Recreate Postgres/Redis socket dirs at boot (0770)
├── docker-compose.yml     # Multi-container service definitions (Postgres, Redis, Beszel)
└── .gitignore
```
