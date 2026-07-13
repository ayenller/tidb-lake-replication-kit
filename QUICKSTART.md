# Quick Start — TiDB → S3 → TiDB Lake Replication

One line per concern; see MANUAL.md for details. Run the steps in order
and check the expected result before moving on.

### Step C — Create your configuration
**Why:** every later command reads its values (bucket, tables, client command lines) from `config.env`.
**Command:** `cp config.env.template config.env`, then fill in the placeholders (the two `TIDB_*` trust values can wait until Step 0).
**Expected:** `bash -c 'source config.env; printf "%s\n" "${SRC_TABLES[@]}"'` prints one clean table name per line.

### Step P — Prerequisites check
**Why:** the kit assumes an S3 bucket, a running TiCDC changefeed (Canal-JSON, covering every table), and working clients — verify before touching anything.
**Command:** `aws sts get-caller-identity` · `aws s3 ls s3://<bucket>/<prefix>/metadata` · `SELECT 1` through both `SRC_SQL_CLIENT` and `SQL_CLIENT`.
**Expected:** your account ARN, a *recent* metadata timestamp, and `1` from both clients.

### Step 0 — Fill in the Lake credentials
**Why:** the cross-account trust needs `TIDB_PRINCIPAL_ROLE_ARN` and `TIDB_EXTERNAL_ID`, provided by TiDB after you create the Lake.
**Command:** none — paste both into `config.env` (fallback: `./setup.sh probe`).
**Expected:** no placeholders left in the two variables.

### Step 1 — Create the cross-account IAM role
**Why:** the Lake reads your bucket by assuming an IAM role in your account.
**Command:** `./setup.sh iam`
**Expected:** stack `CREATE_COMPLETE`; `CROSS_ACCOUNT_ROLE_ARN` written back into `config.env`.

### Step 2 — Generate the per-table schemas
**Why:** each table's DDL, extraction casts, and primary keys are introspected from the upstream — nothing hand-written.
**Command:** `./setup.sh schema`
**Expected:** one `wrote schema.d/<table>.env` line per table; fails if a table has no primary key.

### Step 3 — Generate the SQL
**Why:** produce all Lake SQL as inspectable files before anything runs.
**Command:** `./setup.sh gen`
**Expected:** `sql/01_setup.sql` plus start/stop/status/teardown, and `sql/init/<table>.sql` per table when `SNAPSHOT_S3_URI` is set.

### Step 4 — Apply to the Lake
**Why:** create the database, the shared S3 connection, and every per-table object; tasks start out suspended.
**Command:** `./setup.sh apply`
**Expected:** no errors; `SHOW TASKS;` shows one suspended task pair per table.

### Step 5 — Full initialization *(optional)*
**Why:** the changefeed is incremental-only; this bulk-loads pre-existing rows from dumps you exported to `<SNAPSHOT_S3_URI>/<table>/`.
**Command:** `./setup.sh snapshot` (or run individual `sql/init/<table>.sql` by hand). Run **before** start.
**Expected:** per table: `COPY INTO` with 0 errors and a row count matching the export.

### Step 6 — Start the incremental tasks
**Why:** resume each merge task, then its load task — the pipeline goes live.
**Command:** `./setup.sh start`
**Expected:** `SHOW TASKS;` shows every pair `Started`.

### Step V — End-to-end verification
**Why:** prove the full loop before handing over.
**Command:** on the upstream, `INSERT` / `UPDATE` / `DELETE` one row each in a replicated table; wait 1–2 × `LOAD_SCHEDULE`; then `./setup.sh status`.
**Expected:** the Lake target table matches the upstream final state exactly; task history shows both tasks `SUCCEEDED`.
