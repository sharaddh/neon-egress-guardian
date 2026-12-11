# Neon Egress Guardian

A self-contained kit that keeps a Neon Postgres application running on the **Free plan** without ever hitting the hard data-transfer limit, which suspends compute and takes the app offline.

When a project reaches 90% of its 5 GB monthly transfer allowance, the kit takes an encrypted backup, restores it into a second Neon project, and repoints the application — automatically, with email alerts at every stage.

It is plain Bash plus a small Express middleware. No frameworks, no hidden services, nothing to learn beyond the scripts in this folder.

---

## The problem it solves

Neon Free gives **each project** 5 GB of public network transfer per month. At 100% the compute is suspended; the database stops answering and the app goes down. There is no soft throttle.

Upgrading to a paid plan removes the limit but costs money every month. This kit takes the other route: **rotate between two Free projects**. Each project has its own 5 GB allowance, so the app can bounce between them forever at zero database cost.

---

## What it does

1. **Measures real usage.** Every 10 minutes it reads the active project's `data_transfer_bytes` from the Neon API. This is the per-project meter the Free plan actually enforces.
2. **Warns early.** Sends email at 50 / 60 / 70 / 80 / 90 / 95% of the 5 GB allowance, once per threshold per billing period.
3. **Backs up safely.** At 90% it takes a full encrypted `pg_dump`, uploads it to Cloudflare R2, and keeps a permanent dated copy.
4. **Switches cleanly.** It restores that backup into the standby Neon project, points the app at it, redeploys, and verifies health before declaring success.
5. **Fails safe.** If anything breaks mid-switch, it turns maintenance mode off, leaves the app on the original database, and emails which step failed. No half-migrated state.

---

## Why the switch happens at 90%, not 95%

A database dump is itself network transfer. `pg_dump` streams the data out of Neon, and compression only happens on the client **after** the bytes have already crossed the network. So the dump costs roughly the size of the database.

```
allowance 5.00 GB
at 90% used 4.50 GB  ->  0.50 GB left  -> dump only fits if DB < 0.50 GB
at 95% used 4.75 GB  ->  0.25 GB left  -> almost never fits
at 100%             ->  compute suspended, dump impossible
```

That means there is exactly **one safe dump**, and it must be the one that performs the switch. So the backup and the cutover are the same event, run at 90%.

Before dumping, the cutover checks `database size + safety margin` against the remaining transfer. If it does not fit, it **does not dump** — it emails you instead of bricking the database.

---

## The two-project model

You need two Neon **projects**, not two accounts.

```
slot A (active)  --90%-->  backup -> restore into B -> app points to B
slot B (active)  --90%-->  backup -> restore into A -> app points to A
```

- Only one project is active at a time.
- After a cutover, the old project becomes the standby and its quota resets next billing period.
- The kit stores which slot is active in object storage, so every run agrees on the current state.

---

## How a cutover runs

1. **Preflight**
   - The standby must be a different database (same-host guard).
   - The standby's PostgreSQL major version must not be older.
   - The dump must fit in the remaining transfer (`logical_size + margin`).
   - Any failure here sends an email and stops before touching the app.

2. **Maintenance on**
   - Sets `MAINTENANCE_MODE=true` on the app and redeploys.
   - While on, every `/api/*` call returns `503` with `Retry-After`, so no writes land in the old database mid-move. `/api/health` and `/api/ready` stay reachable.
   - Waits for the app to be healthy.

3. **Backup**
   - `pg_dump` -> validate -> checksum -> age-encrypt -> upload to R2 -> download again and verify.
   - Copies the archive to `rotation/YYYY-MM-DD/...`, a prefix the retention job never deletes.

4. **Reset and restore**
   - Drops the standby's `public` schema.
   - Restores that exact archive with `pg_restore --single-transaction`.
   - Runs post-checks: migration table present, table counts, foreign keys.

5. **Switch**
   - Updates the app's database URLs through the Render API.
   - Sets `MAINTENANCE_MODE=false`, redeploys, and polls `/api/health`.

6. **Flip the slot**
   - Writes the new active/standby pair to object storage.
   - Sends a success email with the archive location and usage at switch time.

Any error after step 2 triggers a rollback: maintenance is disabled, the app keeps using the original database, and the failure email names the stage.

---

## Folder layout

```
.
├── README.md               This file
├── backup/                 Encrypted backup and restore pipeline
│   ├── backup.sh           dump -> verify -> encrypt -> upload -> verify
│   ├── restore.sh          download -> checksum -> decrypt -> restore -> post-check
│   ├── lib.sh              shared storage, locking, checksum, helpers
│   ├── preflight.sh        dependency and credential checks
│   ├── encrypt.sh          age encryption
│   ├── decrypt.sh          age decryption
│   ├── retention.sh        prune old hourly/daily copies
│   ├── verify.sh           archive integrity check
│   ├── Dockerfile          Postgres client + age + rclone + jq
│   ├── docker-entrypoint.sh
│   ├── .env.backup.example documented configuration, no secrets
│   └── test/               end-to-end and restore-drill scripts
├── ops/                    The watcher and cutover
│   ├── egress-watch.sh     poll usage, email thresholds, trigger cutover
│   ├── cutover.sh          maintenance -> backup -> restore -> redeploy -> flip
│   ├── lib-ops.sh          Neon/Render/Resend/state helpers
│   ├── Dockerfile          cron image built on the backup tool image
│   ├── .env.ops.example    documented configuration, no secrets
│   └── README.md           operator runbook
└── app-integration/        The app-side guard used during a cutover
    ├── maintenance.ts      returns 503 + Retry-After for /api/* when enabled
    ├── maintenance.test.ts vitest coverage
    ├── config-snippet.txt  env vars to add
    ├── app-snippet.txt     where to mount the middleware
    └── render-snippet.yaml web + cron service wiring
```

---

## Requirements

| Service | Purpose | Notes |
|---|---|---|
| Neon | Two Free projects | Same region, same PostgreSQL major version |
| Neon API key | Read usage and database size | Read-only; no data access |
| Render | Hosts the app and the cron | Cron job needs a `starter` plan (~$1/mo) |
| Render API key | Update app env vars and redeploy | Copy the `srv-...` service ID |
| Cloudflare R2 | Backup storage | Same bucket as normal backups works |
| age | Backup encryption | Public key for backup, private key for restore |
| Resend | Alert email | Verify a sender domain, or test with `onboarding@resend.dev` |

The age private key is normally a file. Because Render cron containers have no persistent disk, you can instead pass the key **content** as `AGE_IDENTITY`; the scripts write it to a `0600` file at runtime.

---

## Configuration

All settings are environment variables, documented in `ops/.env.ops.example` and `backup/.env.backup.example`. The important ones:

```
# Neon
NEON_API_KEY=
NEON_PROJECT_ID_A=        # usually the original project
NEON_PROJECT_ID_B=        # standby project
DATABASE_URL_A=           # pooled, used by the app
DATABASE_URL_UNPOOLED_A=  # direct, used by pg_dump / migrations
DATABASE_URL_B=
DATABASE_URL_UNPOOLED_B=

# Render
RENDER_API_KEY=
RENDER_SERVICE_ID=

# Email
RESEND_API_KEY=
ALERT_EMAIL_TO=
ALERT_EMAIL_FROM=

# Storage and encryption
STORAGE_BACKEND=s3
R2_ACCOUNT_ID=
R2_BUCKET=
R2_ACCESS_KEY_ID=
R2_SECRET_ACCESS_KEY=
AGE_RECIPIENTS=
AGE_IDENTITY=

# Tuning (defaults shown)
NEON_FREE_TRANSFER_LIMIT_BYTES=5000000000
EGRESS_THRESHOLDS=50,60,70,80,90,95
EGRESS_SWITCH_PCT=90
EGRESS_AUTO_CUTOVER=1
EGRESS_SAFETY_MARGIN_BYTES=52428800
HEALTHCHECK_URL=https://your-app.onrender.com/api/health
```

No secrets belong in this folder or in git.

---

## Deploying

1. **Create the standby project.** New Neon project, same region, same PostgreSQL major as the original. Copy its pooled and unpooled connection strings.
2. **Collect credentials.** Neon API key, Render API key + service ID, Resend API key, R2 credentials, age keys.
3. **Fill the env vars** from `ops/.env.ops.example` and `backup/.env.backup.example`.
4. **Add the maintenance middleware** to the app (see `app-integration/`): mount it on `/api` before any route that writes, and add `MAINTENANCE_MODE` / `MAINTENANCE_RETRY_AFTER` to the web service.
5. **Create the cron job** on Render using `ops/Dockerfile`, schedule `*/10 * * * *`, with the env vars above. The image entrypoint runs `egress-watch.sh --live`.

---

## Day-to-day operations

Everything is dry-run unless you explicitly pass `--live`.

```bash
# Read-only usage report. Calls the Neon API, changes nothing.
bash ops/egress-watch.sh --print

# Simulate threshold emails and the cutover decision.
bash ops/egress-watch.sh

# Simulate a full cutover without touching anything.
bash ops/cutover.sh --reason "drill"

# Real actions, only when you mean it.
bash ops/egress-watch.sh --live
bash ops/cutover.sh --live --reason "manual switch"
```

`--print` returns JSON:

```json
{
  "slot": "A",
  "project": "fragrant-sky-09198255",
  "billingPeriodStart": "2026-12-01T00:00:00Z",
  "usedBytes": 123456789,
  "limitBytes": 5000000000,
  "percent": 2.47,
  "switchPercent": 90
}
```

### Restore drill

Before trusting the automation, prove a restore works into the standby:

```bash
cd backup
env -u DATABASE_URL -u DATABASE_URL_UNPOOLED -u BACKUP_DATABASE_URL \
  TARGET_DATABASE_URL="$DATABASE_URL_UNPOOLED_B" \
  ./restore.sh --latest-daily --target-url "$DATABASE_URL_UNPOOLED_B" --yes
```

Then confirm the post-check table counts match production.

---

## Failure handling

| Failure | What happens |
|---|---|
| Neon API rejects the key | Watcher exits non-zero; no email; Render marks the run failed |
| Not enough headroom at 90% | Email "cannot safely back up"; no maintenance, no dump |
| Backup fails | Rollback to the active slot; email with the failing stage |
| Restore fails | Rollback; standby is left dirty and reset on the next attempt |
| Render env update fails | Rollback; app keeps the original URL |
| Health check fails after switch | Rollback to the old project and URL |
| Rotation state cannot be written | App runs on the new slot, but an email warns the watcher may still poll the old one |
| Cron container restarts mid-cutover | Next run re-reads state; a failed run already rolled maintenance back |

---

## Costs

| Item | Cost |
|---|---|
| Neon | $0 (two Free projects) |
| Render cron | ~$1/month (`starter`) |
| Cloudflare R2 | Storage only; egress is free |
| Resend | Free tier covers alert volume |

---

## Limitations

- **Not high availability.** This is a cost guard and a controlled failover, not replication. Expect a short maintenance window during a cutover (dump + restore + redeploy + health check).
- **Usage is approximate.** Neon documents `data_transfer_bytes` as monitoring-grade, not billing-grade. The kit treats a 90% reading as "at least 90%" and switches early.
- **One dump per cycle.** The backup consumes transfer, so the backup and the switch are the same operation.
- **Migrations are not handled here.** They continue to run through the app's normal start command against whichever project is active.
- **Requires a real standby.** Restoring into a differently-major-version project will refuse; create the standby with the same PostgreSQL major.

---

## Safety notes

- Dry-run is the default. Nothing touches Neon, Render, or a database without `--live`.
- The standby reset only ever targets the project that is **not** active, and a same-database guard runs first.
- Backups are encrypted before upload; the private key never leaves your control.
- The permanent `rotation/` archive is never pruned by retention.
- Every cutover is reversible by flipping the slot back; the old project is left intact.
