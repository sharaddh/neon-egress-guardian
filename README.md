# Neon Egress Guardian

A small, self-contained kit that keeps a Neon Postgres app alive on the Free plan.

Neon's Free plan gives each project 5 GB of public network transfer per month. When that limit is hit, compute is suspended and the app goes down. Upgrading is the easy answer; this kit is the careful one: it watches real usage, warns you early, takes an encrypted backup before the limit is reached, and moves the app to a standby Neon project with a fresh allowance.

It is built around Neon, Render, Cloudflare R2, age encryption, and Resend. The pieces are plain Bash + a tiny Node/Express middleware, so you can read and audit every step.

## What's inside

```
neon-egress-guardian/
  backup/                 Encrypted pg_dump backup + restore pipeline
    backup.sh             dump -> verify -> age encrypt -> upload to R2 -> verify
    restore.sh            download -> checksum -> decrypt -> pg_restore -> post-check
    lib.sh                shared storage/lock/checksum/helpers
    preflight.sh          dependency + credential checks
    encrypt.sh / decrypt.sh
    retention.sh
    Dockerfile            Postgres 18 client + age + rclone + jq
    .env.backup.example   documented config (no secrets)
    test/                 e2e + restore-drill scripts

  ops/                    The egress watcher and cutover
    egress-watch.sh       polls Neon usage, emails thresholds, triggers cutover
    cutover.sh            maintenance mode -> backup -> restore -> redeploy -> flip
    lib-ops.sh            shared Neon/Render/Resend/state helpers
    Dockerfile            extends the backup tool image for Render cron
    .env.ops.example      documented config (no secrets)
    README.md             operator runbook (setup, drill, failure modes)

  app-integration/        The small app-side guard used during a cutover
    maintenance.ts        returns 503 + Retry-After for /api/* when MAINTENANCE_MODE=on
    maintenance.test.ts   vitest coverage for the guard
    app-snippet.txt       where to mount it (before routes that write)
    config-snippet.txt    env vars to add
    render-snippet.yaml   web + cron service wiring
```

Nothing here contains credentials. The `.env.*.example` files list every variable with comments; real values belong in your own gitignored env file or your host's secret store.

## How it works

1. **Measure for real.** Every 10 minutes the watcher calls `GET /api/v2/projects/{id}` and reads `data_transfer_bytes` for the active project. On the Free plan this is the exact per-project meter (not the paid consumption-history endpoint).

2. **Warn early.** It emails at 50 / 60 / 70 / 80 / 90 / 95% of a 5 GB allowance. Alerts are deduplicated per billing period, so you get one mail per threshold, not one per cron tick.

3. **Switch at 90%, safely.** A database dump is itself network transfer (roughly the DB's logical size; compression happens after the bytes leave Neon). That means there is no safe "backup at 90% and switch at 95%" — the dump is the switch.

   At 90% the cutover:
   - confirms the standby is a different database and not an older Postgres major;
   - confirms `logical_size + safety margin` still fits in the remaining transfer (aborts with an email if not, instead of bricking the DB);
   - turns on maintenance mode so no writes land mid-move;
   - takes an encrypted backup and copies it to a permanent, retention-exempt `rotation/YYYY-MM-DD/` prefix;
   - resets the standby schema and restores that exact archive into it;
   - points the app at the standby, redeploys, waits for `/api/health`;
   - flips the active/standby record in object storage.

4. **Fail safe.** If anything breaks after maintenance mode is on, the cutover turns maintenance back off, leaves the app on the original database, and emails which stage failed. No silent half-moves.

## The two-project model

You need two Neon projects (not two accounts). Each Free project gets its own 5 GB transfer allowance. The watcher tracks whichever project is currently active; after a cutover the old one becomes the standby and its quota resets at the next billing period.

```
slot A (active)  --90%-->  backup -> restore into B -> app points to B
slot B (active)  --90%-->  backup -> restore into A -> app points to A
```

## Quick start

1. Create a second Neon project (same region, same Postgres major). Copy its pooled and unpooled connection strings.
2. Create a Neon API key, a Render API key, a Resend API key, and an R2 bucket/credentials (or reuse the ones you already use for backups).
3. Fill `ops/.env.ops.example` (and `backup/.env.backup.example` if you run backups standalone).
4. Deploy the watcher as a Render cron job using `ops/Dockerfile` (schedule `*/10 * * * *`).
5. Add `MAINTENANCE_MODE` / `MAINTENANCE_RETRY_AFTER` to the web service and mount the maintenance middleware before your API routes (see `app-integration/`).

## Dry-run first

Nothing dangerous happens unless you pass `--live`.

```bash
# read-only usage report (calls the Neon API, changes nothing)
bash ops/egress-watch.sh --print

# simulate alerts + cutover decisions
bash ops/egress-watch.sh

# simulate a full cutover
bash ops/cutover.sh --reason "drill"
```

Run a real restore drill into the standby before you trust the automation. The runbook in `ops/README.md` has the exact command.

## Design choices (and the honest limits)

- **Exact, but approximate.** `data_transfer_bytes` is the right meter for the Free plan, but Neon labels it "approximate, for monitoring, not billing." The kit rounds conservatively and switches at 90%, not 99%.
- **One safe dump.** Because the dump consumes transfer, the backup and the switch are the same event.
- **No persistent disk.** Render cron containers are ephemeral, so rotation/alert state is stored in R2. Live mode refuses to run without object storage.
- **No secrets in git.** The kit reads keys from env vars; the age private key can be passed as `AGE_IDENTITY` content for diskless cron runs.
- **Not a HA system.** This is a cost-guard and a controlled failover, not zero-downtime replication. The maintenance window is the time it takes to dump, restore, redeploy, and pass health checks.

## Costs

- Render cron (starter): about $1/month.
- Neon: $0 for two Free projects.
- Cloudflare R2: storage only (egress is free).
- Resend: free tier covers alert volume.

## Status

Built and validated in dry-run mode. The maintenance middleware has a passing vitest. Shell scripts pass `bash -n`. **It has not been run live** — live use needs the real Neon/Render/Resend/R2 credentials, a real standby project, and one successful restore drill.

## License

Internal tooling. Use and adapt it for your own projects; keep your secrets out of git.