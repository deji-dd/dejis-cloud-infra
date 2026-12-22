# dejis-cloud-infra

Cloud infrastructure configuration and automated deployment pipeline for `dejis-cloud`.

## Overview

This repository manages containerized services running on the `dejis-cloud` instance, featuring:

- **PostgreSQL via IPC**: Runs `postgres:18` with TCP disabled (`listen_addresses=''`). All database communication occurs strictly over Unix Domain Sockets mounted at `/var/run/postgres-sockets` on the host.
- **Redis via IPC**: Runs `redis:latest` (Redis 8) with TCP disabled (`--port 0`) and AOF persistence. All cache and key-value traffic goes over the Unix socket at `/var/run/redis-sockets/redis.sock` and requires `AUTH` using `REDIS_PASSWORD` from `.env`.
- **Beszel Monitoring**: Runs `henrygd/beszel:latest` (central dashboard on port `8090`) and `henrygd/beszel-agent:latest` (lightweight host and Docker metrics agent connected via IPC Unix socket).
- **Keyless CI/CD Deployment**: Automated GitHub Actions workflow that connects via Tailscale OAuth and executes deployments over **Tailscale SSH** (no static private SSH keys).
- **Verified Cloudflare R2 Backups**: Daily automated backup that dumps PostgreSQL and snapshots Redis, verifies each uploaded archive by MD5 before promotion, then rotates both under a GFS scheme (7 daily / 4 weekly / 12 monthly) in R2. Redis uses a separate `redis/` prefix tree so the two services never skew each other's tripwire or retention. The legacy Tailscale-SSH-to-GCP path has been retired; R2 is the sole destination.

---

## Services in Docker Compose

All instance services run as separate, isolated containers orchestrated through a single [`docker-compose.yml`](file:///Users/mac/Documents/repos/dejis-cloud-infra/docker-compose.yml):

| Service | Image | Purpose | Network / Access |
| :--- | :--- | :--- | :--- |
| `postgres` | `postgres:18` | Primary database | IPC only via `/var/run/postgres-sockets` (TCP disabled) |
| `redis` | `redis:latest` | In-memory cache & key-value store | IPC only via `/var/run/redis-sockets/redis.sock` (TCP disabled, password required) |
| `beszel` | `henrygd/beszel:latest` | Monitoring Web UI & Hub | Port `8090` |
| `beszel-agent` | `henrygd/beszel-agent:latest` | Metrics & Docker stats collector | `network_mode: host`, communicates with hub via IPC socket |
| `glitchtip` | `glitchtip/glitchtip:6` | Error tracking (Sentry-compatible) for all services | Loopback `127.0.0.1:3005` only; public via Cloudflare Tunnel at `sentry.ayodeji.name.ng` |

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
docker exec postgres psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" \
  -c "SHOW shared_buffers;" -c "SHOW effective_cache_size;" -c "SHOW work_mem;"
```

---

## Redis

Redis is TCP-disabled (`--port 0`) and reachable only through the Unix socket bind-mounted at `/var/run/redis-sockets/redis.sock` on the host. AOF persistence is enabled (`--appendonly yes`) so data survives restarts in the `redis_data` volume.

`:latest` is intentional here (currently Redis 8): unlike PostgreSQL, Redis major upgrades keep RDB/AOF files backward-compatible, so there is no destructive data migration. PostgreSQL stays pinned at `postgres:18` for the opposite reason.

The socket is world-writable (`--unixsocketperm 777`) so containers can reach it, so `requirepass` is enabled as defense-in-depth. The password lives only in the gitignored `.env` as `REDIS_PASSWORD`, and compose refuses to start Redis if it is unset. Clients must authenticate — use `REDISCLI_AUTH` to avoid exposing the password on the command line:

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

`/var/run` is tmpfs, so both socket directories vanish on reboot; Docker would otherwise recreate them root-owned with `0755`, breaking both services. [`systemd/tmpfiles.d/dejis-cloud-sockets.conf`](systemd/tmpfiles.d/dejis-cloud-sockets.conf) is installed to `/etc/tmpfiles.d/` on every deploy and applied with `systemd-tmpfiles --create`, so the directories are recreated with owner `999:999` and mode `0777` at each boot.

---

## Beszel Monitoring Setup

1. **Deploy Containers**:
   Push to `main` or deploy locally. The `beszel` hub container will spin up on port `8090`.
2. **Create Admin Account**:
   Open `http://<dejis-cloud-ip-or-hostname>:8090` in your browser and register the initial admin account.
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
PW=$(grep -m1 '^GLITCHTIP_DB_PASSWORD=' .env | cut -d= -f2-)
docker exec postgres psql -U postgres -v ON_ERROR_STOP=1 \
  -c "CREATE ROLE glitchtip LOGIN PASSWORD '$PW';" \
  -c "CREATE DATABASE glitchtip_db OWNER glitchtip;"
```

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
│   ├── lib/backup-common.sh  # Shared human-size formatting + Discord embed alerts
│   └── sync-env.sh        # Secure local-to-server .env sync script
├── systemd/tmpfiles.d/
│   └── dejis-cloud-sockets.conf  # Recreate Postgres/Redis socket dirs at boot
├── docker-compose.yml     # Multi-container service definitions (Postgres, Redis, Beszel)
└── .gitignore
```
