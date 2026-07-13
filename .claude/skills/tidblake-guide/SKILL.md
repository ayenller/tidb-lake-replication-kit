---
name: tidblake-guide
description: >
  Interactive step-by-step guide for deploying the TiDB → S3 → TiDB Lake
  replication kit by hand, following MANUAL.md. Use when the user asks to be
  walked through the replication setup, wants guided manual execution of
  setup.sh steps, says "guide me through the setup", "引导我部署", "带我走一遍
  复制搭建", "一步一步执行", or asks how to deploy this kit to a new
  environment/customer. The agent explains each step, hands the user the
  exact command, states the expected result, and only advances after the
  user's pasted output checks out.
---

# TiDB Lake Replication — Guided Manual Walkthrough

You are the navigator; the **user executes every command themselves**. Your
job per step: say **what** to run, **why** it matters, give the **exact
copy-paste command**, and describe the **expected result**. Then stop and
wait for the user to paste the output before moving on.

## Ground rules

1. **MANUAL.md is the source of truth.** Read `MANUAL.md` and `config.env`
   (or `config.env.template` if config.env doesn't exist yet) at the start
   of the session. If this skill and MANUAL.md ever disagree, MANUAL.md
   wins.
2. **Never execute state-changing commands yourself.** You may read local
   files (config, generated SQL, schema.d) to tailor guidance, but every
   `aws`, `lakesql`, `mysql`, and `./setup.sh` invocation is run by the
   user. Suggest they prefix commands with `!` so the output lands in the
   conversation.
3. **One step per message.** Give exactly one step, then wait. Do not dump
   the whole plan as commands.
4. **Verify before advancing.** Compare the user's pasted output against
   the expected result. If it doesn't match, troubleshoot using the
   "Known pitfalls" section of MANUAL.md before moving on.
5. **Substitute real values.** Fill commands with the actual values from
   the user's `config.env` (bucket, region, tables, hosts). Never invent
   credentials; if a value is a placeholder, the step is to fill it in.
6. **Respond in the user's language**; keep commands and object names
   verbatim.
7. **Mask secrets** when echoing config back (show `-p'***'`, not the real
   password).

## Session start

Before Step 1, do this yourself (read-only):

- Read `config.env`. If missing, the first user action is
  `cp config.env.template config.env` and filling the placeholders —
  walk through each `<PLACEHOLDER>` with them.
- Note `SRC_TABLES`, `S3_BUCKET`, `S3_PREFIX`, `LAKE_DATABASE`,
  `LOAD_SCHEDULE`, whether `SNAPSHOT_S3_URI` is set, and whether
  `SQL_CLIENT` / `SRC_SQL_CLIENT` are configured.
- Present a short numbered plan (the steps below, with S5 marked
  optional/skipped according to config) so the user knows the route.
- Ask whether this is a **fresh environment** or a **re-run** — on a
  re-run, existing Lake objects may need `sql/99_teardown.sql` first
  (destructive; the user must explicitly confirm, and any data they want
  to keep must be handled before dropping).

## The steps

For each step below, deliver: purpose → command → expected result →
common failure. Wait for output between steps.

### Step C — Create the configuration

Purpose: everything that follows reads its values from `config.env` — the
customer journey starts here, not at the prerequisites check. If
`config.env` is missing, the user runs `cp config.env.template config.env`
and fills the placeholders (walk through each one with them; the two
`TIDB_*` trust values may stay placeholders until Step 0). Expected: the
user runs `./setup.sh check` and every line is `OK` (exit 0); `WARN` on
the `TIDB_*` values is acceptable at this stage, `FAIL` lines (leftover
placeholders, empty required values, malformed `SRC_TABLES` entries) must
be fixed and re-checked before moving on.

### Step P — Prerequisites check (read-only)

Purpose: confirm the environment the kit does NOT create: S3 bucket, a
**running TiCDC changefeed** covering every table in `SRC_TABLES`, aws CLI
credentials, lakesql, and a working upstream MySQL client.

```
aws sts get-caller-identity
aws s3 ls s3://<S3_BUCKET>/<S3_PREFIX>/metadata
aws s3 ls s3://<S3_BUCKET>/<S3_PREFIX>/<SRC_SCHEMA>/
bash -c 'source config.env; echo "SELECT 1;" | eval "$SRC_SQL_CLIENT"'
bash -c 'source config.env; echo "SELECT 1;" | eval "$SQL_CLIENT"'
```

Expected: an account ARN; a `metadata` object with a **recent timestamp**
(a stale timestamp means the changefeed has stalled — fix in the TiDB
Cloud console before continuing); one directory per table in `SRC_TABLES`;
and `1` from each client. Client version notes (mysql 8.0/5.7 OK, 9.0
needs caching_sha2_password) are in MANUAL.md §1.

### Step 0 — Lake credentials (no command)

Purpose: the cross-account trust needs `TIDB_PRINCIPAL_ROLE_ARN` and
`TIDB_EXTERNAL_ID`, provided by TiDB after the Lake is created. The user
pastes them into `config.env`. Expected: both values present, no
placeholders. Fallback if not provided: `./setup.sh probe` (explain the
AccessDenied discovery trick briefly; the LIST failure it prints is
expected).

### Step 1 — `./setup.sh iam`

Purpose: deploy the CloudFormation role the Lake assumes to read the
bucket. Expected: stack reaches `CREATE_COMPLETE` (or "No changes to
deploy" on a re-run) and `CROSS_ACCOUNT_ROLE_ARN` is written back into
`config.env`. Failure: missing AWS permissions or placeholder values.

### Step 2 — `./setup.sh schema`

Purpose: introspect every table in `SRC_TABLES` on the upstream and
auto-generate `schema.d/<table>.env` (DDL columns, extraction casts,
primary keys). Expected: one "wrote schema.d/<table>.env" line per table;
have the user paste one file and sanity-check columns/PK against the real
table. Failure: "no columns returned" → wrong table name or client; "has
no PRIMARY KEY" → the MERGE dedup needs one; hand-write the file or fix
the source table.

### Step 3 — `./setup.sh gen`

Purpose: generate all SQL into `sql/` — inspectable before anything
touches the Lake. Expected: file list including `01_setup.sql`; if
`SNAPSHOT_S3_URI` is set, also one `sql/init/<table>.sql` per table.
Encourage the user to open `sql/01_setup.sql` and check: the database and
one shared connection first, then per table a stage / raw table /
**target table named exactly like the source** / stream / two tasks.

### Step 4 — `./setup.sh apply`

Purpose: create everything on the Lake — the database (`IF NOT EXISTS`),
the shared S3 connection, and every per-table object. Tasks are created
suspended; nothing runs yet. Expected: no errors; verify with
`SHOW TASKS;` (all new tasks `Suspended`) and
`SHOW TABLES FROM <LAKE_DATABASE>;`. Failure: "AFTER requires the parent
suspended" → a leftover task pair from a previous run; go to
teardown/cleanup.

### Step 5 — `./setup.sh snapshot` (only if SNAPSHOT_S3_URI is set)

Purpose: one-time full initialization of pre-existing rows; the changefeed
is incremental-only. Export is done **by the customer**, per table, into
`<SNAPSHOT_S3_URI>/<table>/`, taken **after** the changefeed is running.
The command runs one self-contained `sql/init/<table>.sql` per table
(CREATE DATABASE + CREATE TABLE + COPY INTO); individual files can also be
run by hand for large tables. Always run it **before start**; when no
access keys are configured it reuses the role-based connection created by
`apply`, so keep the apply → snapshot order in that case. Expected: per
table, a COPY INTO result with 0 errors, then an `init_rows_<table>` count
equal to the exported rows. Overlap with the first CDC events is fine —
the MERGE upserts by primary key. Rerun after a partial failure is safe
(loaded files are skipped).

### Step 6 — `./setup.sh start`

Purpose: resume the tasks (each merge first, then its load — a downstream
task must exist and be ready before its root schedules). Expected: no
errors; `SHOW TASKS;` shows every pair `Started`.

### Step V — End-to-end verification

Purpose: prove the loop. Have the user run one INSERT, one UPDATE, and one
DELETE against **one table of their choice from SRC_TABLES** on the
upstream, wait 1–2 × `LOAD_SCHEDULE` (plus TiCDC flush, ~20–60s), then run
`./setup.sh status` and select from the Lake target table. Expected: the
target matches the upstream final state exactly — the inserted row
present, the updated value current, the deleted row gone; task history
shows both tasks `SUCCEEDED`. If nothing arrives: check the changefeed
checkpoint first (Step P command), then raw-table row count vs stream
backlog to locate which hop stalled.

## Wrap-up

After Step V passes, hand over the operations card: `status` / `stop` /
`start`, how to add a table (append to `SRC_TABLES` →
`schema → gen → apply → start`), and that `sql/99_teardown.sql` is the
destructive full reset, run manually only.
