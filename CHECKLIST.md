# TiDB → S3 → TiDB Lake Replication: Complete Ops Checklist

Verified end-to-end on 2026-07-13 (multi-table config + full initialization).

## Phase 0: Prerequisites

- [ ] `aws` CLI installed with valid credentials: `aws sts get-caller-identity` returns your account
- [ ] `lakesql` installed (for connecting to TiDB Lake)
- [ ] An S3 bucket (e.g. `my-cdc-bucket`) in the same region as the Lake
- [ ] The TiDB Lake connection DSN (host / user / password / warehouse)
- [ ] The upstream TiDB cluster is reachable (for TiDB Cloud use mysql-client **8.0 or 5.7**
      with `--ssl-mode=REQUIRED`; 5.7 re-verified working on 2026-07-13 — the earlier SNI
      failure no longer reproduces; 9.0 still fails against default accounts (the client
      dropped `mysql_native_password`) but works once the TiDB user is switched to
      `caching_sha2_password` — verified)

## Phase 1: Create and edit config.env

- [ ] `cp config.env.template config.env`
- [ ] `AWS_REGION` / `STACK_NAME` / `S3_BUCKET` / `S3_PREFIX`
- [ ] `SRC_SCHEMA` / `SRC_TABLES`: upstream database + the array of tables to replicate
      (the changefeed must cover all of them)
- [ ] `SRC_SQL_CLIENT`: mysql command line for the upstream TiDB (with `-N -B`,
      used by the automatic schema generator)
- [ ] `LAKE_DATABASE` / `LAKE_WAREHOUSE` / `LOAD_SCHEDULE` (use `1 MINUTE` while testing)
- [ ] Table schemas are NOT hand-written: `./setup.sh schema` generates `schema.d/<table>.env`
- [ ] `SQL_CLIENT`: `export LAKESQL_DSN='lake://user:pass@host:443/default?warehouse=default'; lakesql`
- [ ] `TIDB_PRINCIPAL_ROLE_ARN` / `TIDB_EXTERNAL_ID`:
  - provided by TiDB after you create the Lake → paste them in
  - not received → keep the placeholders and use the probe in Phase 2
- [ ] (Optional) `SNAPSHOT_S3_URI` etc.: fill in when you need the full initialization
      (one subdirectory per table: `<URI>/<table>/`)
- [ ] `./setup.sh check`: everything `OK` (`WARN` on the `TIDB_*` values is acceptable
      until they are filled); any `FAIL` must be fixed first

## Phase 2: Probe the Lake identity (only when Step-0 values are missing)

```sh
./setup.sh probe
```

- [ ] Self-generates an External ID and writes it back into config.env
- [ ] Creates a temporary probe connection in the Lake; `LIST @probe_stage` is
      **expected to fail**
- [ ] Parses the Lake caller out of the AccessDenied error
      (`arn:aws:sts::<lake-account>:assumed-role/<role>/reqsign`)
- [ ] Writes back `TIDB_PRINCIPAL_ROLE_ARN="arn:aws:iam::<lake-account>:root"`

## Phase 3: Create the cross-account IAM role

```sh
./setup.sh iam
```

- [ ] CloudFormation stack deploys successfully
- [ ] The output Role ARN is written back into `CROSS_ACCOUNT_ROLE_ARN`

## Phase 4: Create the changefeed (TiDB side, before any data steps)

- [ ] Create the changefeed in the TiDB Cloud console (or `tiup cdc cli`):
      sink pointing at `s3://<bucket>/<prefix>`, protocol **canal-json**,
      covering every table in `SRC_TABLES`
- [ ] Note: TiCDC **writing** to S3 is authorized separately — it has nothing to do
      with the Lake's read role; configure it in the changefeed wizard
- [ ] Confirm `cdc/metadata` appears in S3 (the changefeed liveness marker)
- [ ] ⚠️ The changefeed is incremental-only; pre-existing rows are exported to S3
      by the customer (Parquet recommended, one subdirectory per table:
      `<SNAPSHOT_S3_URI>/<table>/`) and imported with `./setup.sh snapshot`
      in Phase 5 — export only after the changefeed is running

## Phase 5: Generate and apply the Lake-side SQL

```sh
./setup.sh schema   # introspect the source tables into schema.d/<table>.env
./setup.sh gen      # generate sql/01~99 (plus sql/init/<table>.sql when snapshot is on)
./setup.sh apply    # database + shared connection + per-table stage/raw/target/stream/task pair (tasks suspended)
./setup.sh snapshot # (optional) full initialization: runs sql/init/<table>.sql per table
                    # (create db + table + COPY INTO the customer-exported dump; files can be run one at a time)
                    # run BEFORE start; without access keys it reuses the role-based connection, so after apply
./setup.sh start    # RESUME each merge task first, then its load task
```

- [ ] Verify the cross-account channel: `LIST @<stage>` returns no AccessDenied
      (an empty result is normal)
- [ ] `SHOW TASKS;` shows one task pair (load + merge) per table, all Started

## Phase 6: End-to-end verification

- [ ] Run test DML on the upstream (covering all three event types):
      `INSERT` two rows → `UPDATE` one of them → `DELETE` the other
- [ ] Wait 20–60 s and confirm `CDC*.json` data files appear in S3
- [ ] Don't want to wait for the schedule? `EXECUTE TASK <load-task-name>;`
      (only root tasks can be executed manually; the merge follows automatically)
- [ ] Check the event count and contents in `raw_<table>`
- [ ] Check the target table (same name as the source) matches the upstream final state
- [ ] Both tasks show SUCCEEDED in `TASK_HISTORY()`

## Daily operations

```sh
./setup.sh status    # SHOW TASKS + history + row counts + stream backlog
./setup.sh stop      # stop load first, then merge
./setup.sh start     # start merge first, then load
```

- Clean up consumed raw data: `DELETE FROM raw_<table> WHERE ts < <timestamp>;`
- Full teardown: run `sql/99_teardown.sql` manually (destructive, never automated)

## Adding a table

1. Append the table name to the `SRC_TABLES` array in config.env
   (confirm the changefeed covers it)
2. `./setup.sh schema` (regenerates `schema.d/<table>.env` for every table)
3. `./setup.sh gen && ./setup.sh apply && ./setup.sh start`
   (the IAM role and connection are reused — no need to rerun probe/iam;
   already-running tables are protected by `IF NOT EXISTS`)

## Pitfalls we hit (already fixed in the scripts; kept for troubleshooting)

| Symptom | Root cause | Fix |
| --- | --- | --- |
| COPY fails with `Invalid NDJSON row ... meta/schema_*.json` | `PATTERN='.*\.json'` also swallows TiCDC's metadata files | `PATTERN='.*/CDC[0-9]+\.json'` |
| Merge task never fires, stream reports Unknown table | `CREATE STREAM` without a database prefix landed in the session database | Prefix the stream name with `<database>.` |
| Dedup picks the wrong version (UPDATE/DELETE overwritten by INSERT) | Events in one flush batch share the same `ts`, so ordering was random | `ORDER BY es DESC, ts DESC` |
| `EXECUTE TASK` fails with "not a root task" | Only root tasks can be executed manually | Execute the load task; the merge follows |
| Creating the merge task fails on the AFTER dependency | The parent task must be SUSPENDED first | Suspend the load task before creating/dropping dependents |
