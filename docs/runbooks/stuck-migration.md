# Runbook: migration is not progressing

1. `couchcorner migrate status --output json` shows the last committed checkpoint per vBucket.
2. Compare `source_sequence` and `applied_sequence`. A single stalled vBucket indicates a
   stream problem; all vBuckets stalled indicates source credentials or network.
3. Check `cc_migration.jobs.last_error` - it stores a bounded message with credentials redacted.
4. If the job is stuck with no error, the worker is likely blocked on a row lock. Inspect
   `pg_stat_activity` for the migration pool and the `cc_migration.checkpoints` rows it holds.
5. Resuming is safe: `couchcorner migrate resume` re-reads checkpoints and re-requests streams.
   Events are applied idempotently (last-writer-with-verified-CAS), so duplicates are harmless.
6. Never edit checkpoint rows by hand. If a checkpoint is corrupt, restart the migration for
   that bucket with `couchcorner migrate reset --bucket <name> --confirm`.
