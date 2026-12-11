-- Read-only validation queries for a production-like restore drill.
-- Run against the restored/drill database only. Never against production.
\set ON_ERROR_STOP on
\pset pager off

\echo '== migration ledger =='
SELECT
  count(*) AS applied_migrations,
  count(*) FILTER (WHERE finished_at IS NULL) AS unfinished_migrations,
  count(*) FILTER (WHERE rolled_back_at IS NOT NULL) AS rolled_back_migrations
FROM "_prisma_migrations";

\echo '== schema objects =='
SELECT
  (SELECT count(*) FROM information_schema.tables
     WHERE table_schema NOT IN ('pg_catalog', 'information_schema')) AS tables,
  (SELECT count(*) FROM information_schema.views
     WHERE table_schema NOT IN ('pg_catalog', 'information_schema')) AS views,
  (SELECT count(*) FROM information_schema.table_constraints
     WHERE constraint_type = 'FOREIGN KEY'
       AND table_schema NOT IN ('pg_catalog', 'information_schema')) AS foreign_keys,
  (SELECT count(*) FROM pg_constraint
     WHERE contype = 'f' AND NOT convalidated) AS unvalidated_foreign_keys,
  (SELECT count(*) FROM pg_sequences
     WHERE schemaname NOT IN ('pg_catalog', 'information_schema')) AS sequences;

\echo '== exact row counts for every user table =='
SELECT
  schemaname,
  relname,
  (xpath('/row/c/text()',
    query_to_xml(format('select count(*) as c from %I.%I', schemaname, relname),
                 false, true, '')))[1]::text::bigint AS exact_rows
FROM pg_stat_user_tables
ORDER BY exact_rows DESC, schemaname, relname;

\echo '== sequences =='
SELECT schemaname, sequencename, last_value, start_value, increment_by
FROM pg_sequences
WHERE schemaname NOT IN ('pg_catalog', 'information_schema')
ORDER BY schemaname, sequencename;

\echo '== unvalidated foreign keys (must be empty) =='
SELECT conrelid::regclass AS table_name, conname
FROM pg_constraint
WHERE contype = 'f' AND NOT convalidated
ORDER BY 1, 2;

\echo '== restore drill validation complete =='
