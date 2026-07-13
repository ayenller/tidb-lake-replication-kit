# TiDB → S3 → TiDB Lake Replication Kit — User Manual

This kit replicates one or more tables from an upstream TiDB (e.g. TiDB
Cloud) into TiDB Lake, continuously and with row-level fidelity. It automates the guide at
[luyomo/cheatsheet/tidb-lake/replication-from-tidb-to-lake](https://github.com/luyomo/cheatsheet/tree/main/tidb-lake/replication-from-tidb-to-lake),
with several bugs in that guide fixed (see [Known pitfalls](#known-pitfalls)).

```
TiCDC changefeed ──Canal-JSON──▶ S3 ──Task 1: COPY INTO──▶ raw table
                                            (stream tracks new rows)
                                 ──Task 2: MERGE INTO──▶ target table
```

Each replicated table gets its own stage, raw table, stream, and task pair;
one S3 connection is shared by all of them. The target table in TiDB Lake
has **the same name and column schema as the source table** — the replica
is a drop-in mirror (e.g. source `test.user` replicates to Lake
`test.user`).

---

## 1. Prerequisites

Everything in this section must already exist before you run the kit; none of
it is performed by the setup steps below.

- **An S3 bucket** in the same region as your TiDB Lake deployment
  (e.g. `my-cdc-bucket` in `us-west-2`).
- **A running TiCDC changefeed** on the upstream TiDB cluster that covers
  **every table you want to replicate** and writes Canal-JSON to that
  bucket, using the layout
  `s3://<bucket>/<prefix>/{schema}/{table}/{version}/CDCxxxxxx.json`.
  Note the changefeed is **incremental-only**: rows that existed before the
  changefeed started are not replicated. To bring them over, export the
  table to S3 yourself and use the full import step (Step 5 below).
- **`aws` CLI** installed with credentials for the account that owns the
  bucket (`aws sts get-caller-identity` must succeed). Needed to deploy the
  cross-account IAM role via CloudFormation.
- **`lakesql`** installed (`brew install tidbcloud/homebrew-tap/lakesql`) and
  a TiDB Lake DSN (host / user / password / warehouse).
- **A MySQL client that can reach the upstream TiDB**, used by the automatic
  schema generator. For TiDB Cloud use `--ssl-mode=REQUIRED` with
  **mysql-client 8.0** (5.7 also verified working as of 2026-07-13).
  A 9.0 client fails against default TiDB accounts (`mysql_native_password`
  was removed from the client in MySQL 9.0); it works only if the TiDB user
  is created/altered with `IDENTIFIED WITH 'caching_sha2_password'`
  (supported by TiDB ≥ v5.2, verified working). `--ssl-mode=VERIFY_IDENTITY`
  is not possible: the server presents a self-signed "TiDB Cloud CA X1"
  certificate.

---

## 2. Configuration (`config.env`)

All parameters live in `config.env`. Start by copying the template and
filling in the placeholders:

```sh
cp config.env.template config.env
```

The important ones:

| Variable | Meaning |
| --- | --- |
| `AWS_REGION`, `S3_BUCKET`, `S3_PREFIX` | Where the changefeed already writes (see prerequisites) |
| `STACK_NAME` | CloudFormation stack name for the IAM role |
| `TIDB_PRINCIPAL_ROLE_ARN`, `TIDB_EXTERNAL_ID` | Lake-side principal + external ID for the trust policy — provided by TiDB after you create the Lake (see Step 0; `./setup.sh probe` is the fallback) |
| `SRC_SCHEMA`, `SRC_TABLES` | The upstream schema and the **array of tables** to replicate (one entry per table) |
| `SRC_SQL_CLIENT` | MySQL command line for the **upstream** TiDB (include `-N -B`); used by `./setup.sh schema` |
| `LAKE_DATABASE`, `LAKE_WAREHOUSE` | Where the Lake objects are created and which warehouse runs the tasks |
| `LOAD_SCHEDULE` | How often Task 1 pulls files from S3 (e.g. `60 MINUTE`; use `1 MINUTE` while testing) |
| `CONNECTION_NAME` | The one S3 connection object in the Lake, shared by every table's stage |
| `SNAPSHOT_S3_URI`, `SNAPSHOT_PATTERN`, `SNAPSHOT_FILE_TYPE`, `SNAPSHOT_ACCESS_KEY_ID`/`SECRET_ACCESS_KEY` | Optional one-time full initialization (Step 5, per-table `sql/init/<table>.sql`); leave `SNAPSHOT_S3_URI` empty to skip |
| `SQL_CLIENT` | Command that runs SQL against **TiDB Lake** (lakesql DSN); leave empty to only generate SQL files and run them yourself |

Per-table object names are derived automatically from each entry `<t>` in
`SRC_TABLES`: stage `tidb_cdc_<t>_stage`, raw table `raw_<t>`, stream
`raw_<t>_stream`, tasks `task_load_cdc_raw_<t>` / `task_merge_to_<t>`, and
the target table is `<t>` itself — the replica carries the same name as the
source. Per-table schema arrays (`TARGET_COLUMNS`, `EXTRACT_COLUMNS`,
`PRIMARY_KEYS`) live in `schema.d/<t>.env`, auto-generated in Step 2;
hand-write one only if the upstream is unreachable.

---

## 3. Setup — the complete flow

Run the steps in order (`./setup.sh all` runs Steps 1–6 in one go once
Steps C/P/0 are done).
Each step below states **why it exists**, the **command to run** (if any),
and the **expected result** — do not move on to the next step until the
result matches.

### Step C — Create your configuration

**Why:** every command that follows reads its values — bucket, tables,
client command lines — from `config.env`; nothing works before it exists.

**Command:**

```sh
cp config.env.template config.env
```

Then edit `config.env` and fill in everything you already know (see §2 for
the full variable reference): `AWS_REGION` / `S3_BUCKET` / `S3_PREFIX`,
`SRC_SCHEMA` + `SRC_TABLES`, `SRC_SQL_CLIENT`, `LAKE_DATABASE` /
`LAKE_WAREHOUSE` / `LOAD_SCHEDULE`, `SQL_CLIENT`, and optionally the
`SNAPSHOT_*` block. The two `TIDB_*` trust values may stay as placeholders
until Step 0 if TiDB hasn't provided them yet.

**Expected result:** the built-in validator passes:

```sh
./setup.sh check
```

Every line `OK` (green) and exit code 0. `FAIL` lines pinpoint leftover
placeholders, empty required values, or malformed `SRC_TABLES` entries
(bash arrays are whitespace-separated — a stray comma becomes part of the
table name). `WARN` lines are allowed: the two `TIDB_*` trust values may
stay unfilled until Step 0.

### Step P — Prerequisites check

**Why:** confirm the environment the kit does *not* create (see §1) before
touching anything: AWS credentials, a live changefeed covering every table,
and working clients for both the upstream TiDB and the Lake.

**Command:**

```sh
aws sts get-caller-identity
aws s3 ls s3://<S3_BUCKET>/<S3_PREFIX>/metadata
aws s3 ls s3://<S3_BUCKET>/<S3_PREFIX>/<SRC_SCHEMA>/
bash -c 'source config.env; echo "SELECT 1;" | eval "$SRC_SQL_CLIENT"'
bash -c 'source config.env; echo "SELECT 1;" | eval "$SQL_CLIENT"'
```

**Expected result:** your account ARN; a `metadata` object whose timestamp
is **recent** (a stale timestamp means the changefeed has stalled — fix it
in the TiDB Cloud console before continuing); one directory per replicated
table; and `1` from each of the two clients.

### Step 0 — Fill in the Lake credentials *(one-time, no command)*

**Why:** the cross-account trust needs two values that only TiDB can give
you, provided after you create your Lake: `TIDB_PRINCIPAL_ROLE_ARN` (the
AWS principal the Lake uses to assume your role) and `TIDB_EXTERNAL_ID`
(must match between the role's trust policy and the Lake connection).

**Command:** none — paste both values into `config.env`.

**Expected result:** neither variable still holds a placeholder.

> Fallback: if you did not receive these values, `./setup.sh probe` can
> discover them without console/support access — it self-generates an
> External ID, creates a throwaway connection/stage in the Lake, runs
> `LIST @probe_stage`, and parses the Lake's real AWS caller out of the
> resulting STS AccessDenied error (the LIST failure it prints is
> expected), saving both values into `config.env`.

### Step 1 — Create the cross-account IAM role

**Why:** the Lake reads your bucket by assuming an IAM role in *your*
account; this deploys that role (from `tidb-s3-role.yaml`) with the trust
policy scoped to the Lake principal + External ID from Step 0.

**Command:**

```sh
./setup.sh iam
```

**Expected result:** the CloudFormation stack reaches `CREATE_COMPLETE`
("No changes to deploy" on a re-run), and the role ARN is written back
into `config.env` as `CROSS_ACCOUNT_ROLE_ARN`.

### Step 2 — Generate the per-table schemas

**Why:** every table needs three schema arrays (target DDL, Canal-JSON
extraction casts, primary keys) to generate its SQL. This step introspects
`information_schema.columns` on the upstream via `SRC_SQL_CLIENT` so you
never hand-write them. Rerun it whenever a source table's DDL changes or
after adding tables to `SRC_TABLES`.

**Command:**

```sh
./setup.sh schema
```

**Expected result:** one `wrote schema.d/<table>.env` line per table in
`SRC_TABLES`. Spot-check one file: columns, nullability, and PRIMARY_KEYS
must match the real source table. A `has no PRIMARY KEY` error means that
table cannot be deduplicated by the MERGE — fix the source table or
hand-write its `schema.d/<table>.env`.

Type mapping (source → Lake DDL / extraction cast):

| Source type | Lake DDL | Cast |
| --- | --- | --- |
| tinyint / smallint / mediumint / int | `INT` (+ `UNSIGNED`) | `INT` |
| bigint | `BIGINT` (+ `UNSIGNED`) | `BIGINT` |
| decimal(p,s) | `DECIMAL(p,s)` | `DECIMAL(p,s)` |
| float / double | `FLOAT` / `DOUBLE` | same |
| char(n) / varchar(n) | `CHAR(n)` / `VARCHAR(n)` | `VARCHAR` |
| date | `DATE` | `DATE` |
| datetime / timestamp | `TIMESTAMP` | `TIMESTAMP` |
| json | `VARIANT` | `VARIANT` |
| binary / blob family | `BINARY` | `BINARY` |
| text / enum / set / time / year / other | `VARCHAR` | `VARCHAR` |

### Step 3 — Generate the SQL

**Why:** turns config + schemas into inspectable SQL files — nothing
touches the Lake yet, so you can review everything before applying:
`01_setup.sql` (the database and shared connection once, then per table:
stage, raw table, target table, stream, and both tasks),
start/stop/status/teardown scripts covering every table, and — when
`SNAPSHOT_S3_URI` is set — one self-contained full-initialization file per
table under `sql/init/` (Step 5).

**Command:**

```sh
./setup.sh gen
```

**Expected result:** a file list including `sql/01_setup.sql` (plus
`sql/init/<table>.sql` per table when the snapshot feature is on). Open
`sql/01_setup.sql` and check: one shared connection, then per table a
stage / raw table / **target table named exactly like the source** /
stream / two tasks.

### Step 4 — Apply to the Lake

**Why:** creates everything on the Lake in dependency order — the database
(`IF NOT EXISTS`), the shared S3 connection, and every per-table object.
Tasks are created **suspended**, so nothing runs yet.

**Command:**

```sh
./setup.sh apply
```

(If `SQL_CLIENT` is empty, run `sql/01_setup.sql` manually in your Lake
console instead.)

**Expected result:** no errors; `SHOW TASKS;` lists a
`task_load_cdc_raw_<table>` / `task_merge_to_<table>` pair per table, all
`Suspended`; `SHOW TABLES FROM <LAKE_DATABASE>;` lists `raw_<table>` and
`<table>` per table. An "AFTER requires the parent suspended" error means
a leftover task pair from a previous run — clean up with the teardown
script first.

### Step 5 — Full initialization *(optional, one-time)*

**Why:** the changefeed only replicates changes made after it started;
this step bulk-loads the pre-existing rows. To bring over the
pre-existing rows:

1. **Export the tables to S3 yourself** (customer-side; Parquet recommended
   — e.g. Dumpling, `SELECT ... INTO OUTFILE`, or your ETL tool of choice),
   **one subdirectory per table** under a common prefix:
   `<SNAPSHOT_S3_URI>/<table>/`. The export should be taken **after** the
   changefeed is already running, so no changes fall in between.
2. Set `SNAPSHOT_S3_URI` to that common prefix (and, if the dumps live
   outside the bucket the cross-account role can read,
   `SNAPSHOT_ACCESS_KEY_ID` / `SNAPSHOT_SECRET_ACCESS_KEY`) in
   `config.env`, then rerun `./setup.sh gen`. This produces one
   **self-contained initialization file per table**, `sql/init/<table>.sql`,
   each of which creates the Lake database and the target table and then
   bulk-loads that table's dump:

   ```sql
   CREATE DATABASE IF NOT EXISTS <LAKE_DATABASE>;

   CREATE TABLE IF NOT EXISTS <LAKE_DATABASE>.<table> (
       -- columns mirrored from the source, via schema.d/<table>.env
   );

   COPY INTO <LAKE_DATABASE>.<table>
   FROM '<SNAPSHOT_S3_URI>/<table>/'
   CONNECTION = (
       ACCESS_KEY_ID = '<your-access-key-id>',
       SECRET_ACCESS_KEY = '<your-secret-access-key>'
   )
   PATTERN = '.*[.]parquet'
   FILE_FORMAT = (
       TYPE = 'PARQUET'
   );
   ```

**Command:**

```sh
./setup.sh snapshot
```

— or run individual `sql/init/<table>.sql` files by hand to initialize
large datasets table by table.

**Expected result:** per table, one `COPY INTO` result line showing the
loaded file(s) with **0 errors**, followed by an `init_rows_<table>` count
equal to the rows you exported.

**Ordering.** Run the import **before** `start` (Step 6), so the
incremental merge begins on top of the complete snapshot. Each init file
creates the database and target table itself (`IF NOT EXISTS`), so it does
not depend on `apply` for DDL — but when no access keys are configured the
`COPY INTO` references the shared role-based connection, which `apply`
creates, so keep the apply → snapshot order unless
`SNAPSHOT_ACCESS_KEY_ID` / `SECRET_ACCESS_KEY` are set. Overlap between
the snapshot and the first CDC events is harmless: the merge upserts by
primary key, so replayed rows converge to the source state. `COPY INTO`
also skips files it has already loaded, making a rerun after partial
failure safe.

### Step 6 — Start the incremental tasks

**Why:** brings the pipeline to life. For every table the merge task is
resumed first, then its load task — a downstream task must be ready before
its root task schedules.

**Command:**

```sh
./setup.sh start
```

**Expected result:** no errors; `SHOW TASKS;` shows every task pair
`Started`. From now on each load task fires every `LOAD_SCHEDULE`.

### Step V — End-to-end verification

**Why:** prove the whole loop — changefeed → S3 → load → stream → merge —
before handing the pipeline over.

**Command:** on the **upstream**, against one replicated table of your
choice: `INSERT` one row, `UPDATE` another, and `DELETE` a third. Then
wait 1–2 × `LOAD_SCHEDULE` (plus TiCDC flush time, ~20–60 s) and run:

```sh
./setup.sh status
```

**Expected result:** the Lake target table matches the upstream final
state exactly — the inserted row present, the updated value current, the
deleted row gone; `TASK_HISTORY()` shows both tasks `SUCCEEDED`. If
nothing arrives, check the changefeed `metadata` timestamp first (Step P),
then compare the raw-table row count against the stream backlog to locate
which hop stalled.

---

## 4. Operations

```sh
./setup.sh status   # SHOW TASKS, task history, raw/target row counts, stream backlog
./setup.sh stop     # suspend tasks (load first, then merge)
./setup.sh start    # resume tasks (merge first, then load)
```

**Teardown:** `sql/99_teardown.sql` drops every object the kit created
(tasks, stream, both tables, stage, connection). It is destructive — run it
manually, never automated. Dependent tasks must be dropped before their
parent, which the script already orders correctly.

**Adding a table:** append it to `SRC_TABLES` in `config.env` (make sure
the changefeed covers it), then rerun `schema → gen → apply → start`. All
object names derive from the table name, and `CREATE ... IF NOT EXISTS`
leaves the already-running tables untouched.

---

## 5. How it works

Each table in `SRC_TABLES` gets its own independent copy of this pipeline:

1. **Task 1 (`task_load_cdc_raw_<table>`)** runs every `LOAD_SCHEDULE` and
   `COPY INTO`s new Canal-JSON files from the stage into the raw table
   (`raw_<table>`), then purges them from S3. Only files matching
   `.*/CDC[0-9]+\.json` are loaded — TiCDC's pretty-printed
   `meta/schema_*.json` files would break NDJSON parsing.
2. An **append-only stream** on the raw table tracks unconsumed rows.
3. **Task 2 (`task_merge_to_<table>`)** runs `AFTER` Task 1 whenever the
   stream has data. It extracts typed columns from the JSON events,
   deduplicates per primary key keeping the newest event — ordered by `es`
   (TiDB commit timestamp) first, with `ts` only as a tiebreaker (it is
   TiCDC's flush time, identical across a batch) — then applies
   `MERGE INTO` the target: DELETE events delete, others upsert.

---

## 6. Known pitfalls

Fixed in this kit (they exist in the upstream guide):

1. A COPY pattern of `.*\.json` also matches `meta/schema_*.json` and aborts
   the load — the kit uses `.*/CDC[0-9]+\.json`.
2. `CREATE STREAM` without a database prefix lands in the session database
   while the merge task references the qualified name, so the merge never
   fires — the kit qualifies every object with `LAKE_DATABASE`.
3. Deduplicating by `ts DESC` picks a nondeterministic row because `ts` is
   identical across one TiCDC flush batch — the kit orders by `es` first.

Lake task quirks to keep in mind when operating manually:

- `EXECUTE TASK` only works on root tasks (Task 1 here).
- Creating a task with `AFTER` requires the parent task to be suspended.
- A parent task cannot be dropped until its dependent tasks are dropped.

Client/connection notes:

- TiDB Cloud upstream: see the client requirements in
  [Prerequisites](#1-prerequisites).
- The Lake session database from the DSN may differ from `LAKE_DATABASE`
  (e.g. session `default`, objects in `test`) — this is fine, since all
  generated SQL uses qualified names.

---

## 7. Files

| File | Purpose |
| --- | --- |
| `config.env.template` | Sanitized starting point — copy to `config.env` and fill in the placeholders |
| `config.env` | All parameters (AWS, source tables, upstream/Lake clients) |
| `schema.d/<table>.env` | Auto-generated per-table schema arrays (from `./setup.sh schema`) |
| `tidb-s3-role.yaml` | CloudFormation template for the cross-account IAM role |
| `setup.sh` | Driver: `check / probe / iam / schema / gen / apply / snapshot / start / stop / status / all` |
| `sql/` | Generated SQL (setup, start, stop, status, teardown) |
| `sql/init/<table>.sql` | Per-table full initialization: create database + target table + `COPY INTO` the dump |
