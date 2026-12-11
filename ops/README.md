# Neon egress watchdog and A/B cutover

Keeps the KMJ ERP running on Neon's **Free** plan without ever hitting the
hard 100% data-transfer limit (which suspends compute and takes the app down).

The Free plan gives every Neon **project** 5 GB of public network transfer per
month. Instead of paying for a bigger plan, this system rotates the app between
**two Free projects**:

- Only one project is active at a time.
- When the active project reaches 90% (4.5 GB), the app is moved to the other
  project with a fresh 5 GB allowance.
- Every previous project keeps its data and its own quota history.

## What runs where

| Piece | Runs on | Purpose |
|---|---|---|
| `ops/egress-watch.sh` | Render cron, every 10 min | Reads exact usage, emails thresholds, triggers cutover |
| `ops/cutover.sh` | spawned by the watcher (or by hand) | Maintenance mode, backup, restore, redeploy, slot flip |
| `server/src/middleware/maintenance.ts` | the ERP web service | Returns retryable `503` for `/api/*` while `MAINTENANCE_MODE=true` |
| `backup/backup.sh` / `backup/restore.sh` | invoked by cutover | Existing encrypted backup + restore pipeline (unchanged) |

State lives in R2 (`ops/state/*.json`, `rotation/...`), because Render cron
containers have no persistent disk.

## Thresholds

`EGRESS_THRESHOLDS=50,60,70,80,90,95` — one email per threshold per billing
period, deduplicated in `ops/state/egress.json`.

At **90%** the cutover runs automatically (set `EGRESS_AUTO_CUTOVER=0` to only
get emails). 95% is a warning that the switch did not happen and you are close
to suspension.

Percentages use `data_transfer_bytes / 5_000_000_000`. Neon's GB is treated as
10^9 bytes, which is *smaller* than 5 GiB, so alerts fire slightly early — on
purpose.

## Why the switch happens at 90%, not 95%

A `pg_dump` is itself network transfer, roughly the size of the database
(compression happens on the client after the bytes have already left Neon).
Once usage is at 95% there may not be enough headroom left to dump, and at 100%
compute is suspended and the dump is impossible.

So there is exactly **one safe dump**, and it is the one that performs the
switch. `cutover.sh` refuses to start if `logical_size + safety margin` is
larger than the remaining transfer, and emails you instead of bricking the DB.

## Cutover sequence

1. **Preflight** — standby is a different database, PostgreSQL major is not
   older, and the dump fits in the remaining transfer.
2. **Maintenance on** — `MAINTENANCE_MODE=true`, redeploy, wait healthy.
   All `/api/*` writes (including provider webhooks) get `503` + `Retry-After`.
3. **Backup** — `backup/backup.sh` dumps → checksums → age-encrypts → uploads to
   R2 → re-downloads and verifies.
4. **Permanent archive** — server-side copy to `rotation/YYYY-MM-DD/...`, which
   the retention job never deletes.
5. **Reset + restore** — `DROP SCHEMA public CASCADE` on the standby, then
   `backup/restore.sh --file <exact object> --yes` with post-check.
6. **Switch** — Render env `DATABASE_URL` / `DATABASE_URL_UNPOOLED` updated,
   `MAINTENANCE_MODE=false`, redeploy, `/api/health` must pass.
7. **Flip slots** — `rotation.json` now points at the new active project.

Any failure after step 2 triggers a rollback: maintenance is turned off, the app
keeps running on the old database, and an email explains which stage failed.

## One-time setup

### 1. Create the standby project

Create a **second Neon project** (same region, same PostgreSQL major version) and
note its project ID and both connection strings (pooled `-pooler` and unpooled).
You do **not** need a second Neon account.

### 2. Create a Neon API key

<https://console.neon.tech/app/settings/api-keys>. This is only used for
`GET /api/v2/projects/{id}` (usage + size) — not for data access.

### 3. Create a Render API key

<https://dashboard.render.com/u/settings#api-keys>, and copy the `srv-...` ID of
the `kmj-erp` service.

### 4. Create a Resend API key

<https://resend.com/api-keys>. Verify a sending domain, or for a first test use
`onboarding@resend.dev` and send only to the account owner's address.

### 5. Reuse the existing R2 + age material

Same bucket and keys as `backup/.env.backup`. For the cron container, supply the
age private key **body** in `AGE_IDENTITY` (no disk to mount a file); the script
writes it to a `0600` file at runtime.

### 6. Fill in the cron env vars

Copy `ops/.env.ops.example` and set every value, then add them to the
`kmj-neon-egress-watch` cron service in Render. `DATABASE_URL_A` /
`DATABASE_URL_UNPOOLED_A` must be the **original** project; `_B` the standby.

## Running it

Everything is dry-run by default. Dry-run calls the Neon usage API (read-only),
logs the emails it *would* send, and never touches Render or a database.

```bash
# current usage, read-only, safe anywhere
bash ops/egress-watch.sh --print

# simulate the threshold + cutover logic
bash ops/egress-watch.sh

# simulate a cutover without changing anything
bash ops/cutover.sh --reason "drill"

# real actions (only when you mean it)
bash ops/egress-watch.sh --live
bash ops/cutover.sh --live --reason "manual drill"
```

`--print` output is JSON:

```json
{"slot":"A","project":"fragrant-sky-09198255","billingPeriodStart":"...",
 "usedBytes":123456789,"limitBytes":5000000000,"percent":2.47,"switchPercent":90}
```

## Restore drill

Before trusting the system, prove a restore works into the standby:

```bash
cd backup
env -u DATABASE_URL -u DATABASE_URL_UNPOOLED -u BACKUP_DATABASE_URL \
  TARGET_DATABASE_URL="$DATABASE_URL_UNPOOLED_B" \
  ./restore.sh --latest-daily --target-url "$DATABASE_URL_UNPOOLED_B" --yes
```

Then point a scratch `DATABASE_URL` at B and load the app, or just confirm the
post-check table counts match production.

## Failure modes and what happens

| Failure | Behaviour |
|---|---|
| Neon API 401/403 | Watcher exits non-zero, no email; Render marks the run failed |
| Insufficient headroom at 90% | Email "cannot safely back up", **no** maintenance, no dump |
| Backup fails | Rollback to active slot; email with the stage |
| Restore fails | Same rollback; standby left in a dirty state and reset next attempt |
| Render env update fails | Rollback; app keeps the old URL |
| Health check fails after switch | Rollback to the old project + old URL |
| `rotation.json` write fails | App is on B but email warns the watcher may still poll A |
| Cron container restarts mid-cutover | Idempotent: next run re-reads `rotation.json`, and a failed run already rolled maintenance back |

## Cost

- Render cron `starter`: ~$1/month.
- Neon: $0 (two Free projects).
- R2: storage only (egress from R2 is free).
- Resend: free tier is enough for these emails.

## Notes and limits

- Neon's `data_transfer_bytes` is documented as approximate (monitoring, not
  billing). Treat a 90% reading as "at least 90%".
- `logical_size` includes all branches of the active project, so the headroom
  estimate is conservative.
- The standby restore uses `DROP SCHEMA public CASCADE`; it only ever targets the
  project that is **not** active, and the same-database guard runs first.
- 95% still sends an email even though the switch is at 90%, so a missed/failed
  cutover is loud.
- This system does not apply Prisma migrations. Migrations continue to run via
  the app's normal start command against whichever project is active.
