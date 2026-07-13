#!/usr/bin/env bash
# =====================================================================
# TiDB CDC (Canal-JSON via S3) -> TiDB Lake end-to-end setup
# Based on: https://github.com/luyomo/cheatsheet/tree/main/tidb-lake/replication-from-tidb-to-lake
#
# Replicates every table listed in SRC_TABLES (config.env); per-table
# schemas live in schema.d/<table>.env, written by "./setup.sh schema".
#
# Usage:
#   ./setup.sh check     Step C: validate config.env - leftover placeholders,
#                        empty required values, table-array syntax
#   ./setup.sh probe     Step 0 (no console needed): discover the TiDB Lake
#                        principal via a deliberate STS AccessDenied, and
#                        self-generate the External ID
#   ./setup.sh iam       Step 1: deploy the CloudFormation IAM role stack
#   ./setup.sh schema    Step 2: introspect every table in SRC_TABLES on the
#                        upstream TiDB (SRC_SQL_CLIENT) and write the
#                        TARGET_COLUMNS / EXTRACT_COLUMNS / PRIMARY_KEYS
#                        arrays into schema.d/<table>.env
#   ./setup.sh gen       Steps 3-7: generate SQL for all tables into ./sql/
#   ./setup.sh apply     Run the generated setup SQL against TiDB Lake ($SQL_CLIENT)
#   ./setup.sh snapshot  One-time FULL initialization from customer-exported
#                        dumps: runs per-table sql/init/<table>.sql, each of
#                        which creates the database + target table and COPY
#                        INTOs ${SNAPSHOT_S3_URI}<table>/. Run BEFORE "start"
#   ./setup.sh start     Resume tasks (each merge task first, then its load task)
#   ./setup.sh stop      Suspend tasks (each load task first, then its merge task)
#   ./setup.sh status    Show task status / history / row counts / stream backlog
#   ./setup.sh all       iam + schema + gen + apply + snapshot + start
# =====================================================================
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG="${DIR}/config.env"
SQL_DIR="${DIR}/sql"
SCHEMA_DIR="${DIR}/schema.d"
TEMPLATE="${DIR}/tidb-s3-role.yaml"

[[ -f "$CONFIG" ]] || { echo "ERROR: $CONFIG not found"; exit 1; }
# shellcheck disable=SC1090
source "$CONFIG"

log() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
die() { echo "ERROR: $*" >&2; exit 1; }

# Persist KEY="value" back into config.env
persist_config() {
  local key="$1" value="$2"
  if grep -q "^${key}=" "$CONFIG"; then
    sed -i.bak "s|^${key}=.*|${key}=\"${value}\"|" "$CONFIG" && rm -f "$CONFIG.bak"
  else
    printf '%s="%s"\n' "$key" "$value" >> "$CONFIG"
  fi
}

# Derive all per-table object names from one source table name
set_table_names() {
  local t="$1"
  STAGE_NAME="tidb_cdc_${t}_stage"
  RAW_TABLE="raw_${t}"
  # Target table name is identical to the source table, so the replica in
  # TiDB Lake is a drop-in mirror of ${SRC_SCHEMA}.<table>
  TARGET_TABLE="${t}"
  STREAM_NAME="${RAW_TABLE}_stream"
  TASK_LOAD="task_load_cdc_raw_${t}"
  TASK_MERGE="task_merge_to_${TARGET_TABLE}"
}

# Load the schema arrays for one table from schema.d/<table>.env
load_table_schema() {
  local t="$1" f="${SCHEMA_DIR}/${t}.env"
  [[ -f "$f" ]] || die "missing $f - run './setup.sh schema' first (or hand-write it)"
  TARGET_COLUMNS=() ; EXTRACT_COLUMNS=() ; PRIMARY_KEYS=()
  # shellcheck disable=SC1090
  source "$f"
}

# ---------------------------------------------------------------------
# Step C: validate config.env before anything else runs.
# ---------------------------------------------------------------------
cmd_check() {
  local fail=0
  ok()   { printf '  \033[1;32mOK\033[0m   %s\n' "$*"; }
  warn() { printf '  \033[1;33mWARN\033[0m %s\n' "$*"; }
  bad()  { printf '  \033[1;31mFAIL\033[0m %s\n' "$*"; fail=1; }

  log "Checking config.env"

  # Required scalars: non-empty and no <PLACEHOLDER> left
  local var val
  for var in AWS_REGION STACK_NAME S3_BUCKET S3_PREFIX SRC_SCHEMA \
             LAKE_DATABASE LAKE_WAREHOUSE LOAD_SCHEDULE CONNECTION_NAME; do
    val="${!var:-}"
    if [[ -z "$val" ]]; then
      bad "$var is empty"
    elif [[ "$val" == *"<"* || "$val" == *YOUR_ACTUAL* ]]; then
      bad "$var still holds a placeholder: $val"
    else
      ok "$var = $val"
    fi
  done

  # Table array: non-empty, each name a clean identifier (catches the
  # classic stray comma - bash arrays are whitespace-separated)
  if [[ ${#SRC_TABLES[@]} -eq 0 ]]; then
    bad "SRC_TABLES is empty"
  else
    local t tables_ok=1
    for t in "${SRC_TABLES[@]}"; do
      if [[ ! "$t" =~ ^[A-Za-z0-9_]+$ ]]; then
        bad "SRC_TABLES entry '$t' is not a clean table name (commas/quotes/spaces?)"
        tables_ok=0
      fi
    done
    if [[ $tables_ok -eq 1 ]]; then
      ok "SRC_TABLES: ${#SRC_TABLES[@]} table(s): ${SRC_TABLES[*]}"
    fi
  fi

  # Trust values: allowed to be placeholders until Step 0
  for var in TIDB_PRINCIPAL_ROLE_ARN TIDB_EXTERNAL_ID; do
    val="${!var:-}"
    if [[ -z "$val" || "$val" == *"<"* || "$val" == *PROVIDED_BY_TIDB* || "$val" == *YOUR_EXTERNAL_ID* ]]; then
      warn "$var not filled yet - required by Step 0 (TiDB provides it; './setup.sh probe' is the fallback)"
    else
      ok "$var is set"
    fi
  done

  # Optional clients / snapshot: warn about the consequences of leaving them empty
  if [[ -z "${SRC_SQL_CLIENT:-}" ]]; then
    warn "SRC_SQL_CLIENT empty - './setup.sh schema' unavailable; hand-write schema.d/<table>.env"
  else
    ok "SRC_SQL_CLIENT is set"
  fi
  if [[ -z "${SQL_CLIENT:-}" ]]; then
    warn "SQL_CLIENT empty - generated SQL must be run manually against the Lake"
  else
    ok "SQL_CLIENT is set"
  fi
  if [[ -n "${SNAPSHOT_S3_URI:-}" ]]; then
    if [[ "$SNAPSHOT_S3_URI" == *"<"* ]]; then
      bad "SNAPSHOT_S3_URI still holds a placeholder: $SNAPSHOT_S3_URI"
    elif [[ -z "${SNAPSHOT_ACCESS_KEY_ID:-}" ]]; then
      ok "snapshot enabled (${SNAPSHOT_S3_URI}, ${SNAPSHOT_FILE_TYPE:-?}); no keys -> reuses the role-based connection, so run it after 'apply'"
    else
      ok "snapshot enabled (${SNAPSHOT_S3_URI}, ${SNAPSHOT_FILE_TYPE:-?}) with access keys"
    fi
  else
    ok "snapshot disabled (SNAPSHOT_S3_URI empty) - incremental only"
  fi

  if [[ $fail -ne 0 ]]; then
    die "fix the FAIL items above, then rerun './setup.sh check'"
  fi
  log "config.env looks good. Next: ./setup.sh probe (if Step 0 values missing) or ./setup.sh iam"
}

# ---------------------------------------------------------------------
# Step 0 (alternative to console/support): probe the Lake principal.
# Create a connection whose trust cannot match yet, LIST the stage, and
# read the Lake caller identity out of the STS AccessDenied error:
#   User: arn:aws:sts::<lake-account>:assumed-role/<role-name>/reqsign
# Trust policy then uses arn:aws:iam::<lake-account>:root + ExternalId
# (the STS ARN may hide the IAM role path, so account-root is safer).
# ---------------------------------------------------------------------
cmd_probe() {
  [[ "$S3_BUCKET" != "YOUR_ACTUAL_BUCKET_NAME" ]] || die "edit S3_BUCKET in config.env first"

  # 1) Self-generate the External ID if still a placeholder
  if [[ -z "${TIDB_EXTERNAL_ID:-}" || "$TIDB_EXTERNAL_ID" == "YOUR_EXTERNAL_ID_FROM_TIDB" ]]; then
    TIDB_EXTERNAL_ID="tidb-lake-$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
    persist_config TIDB_EXTERNAL_ID "$TIDB_EXTERNAL_ID"
    log "Generated External ID: $TIDB_EXTERNAL_ID (saved to config.env)"
  fi

  # 2) Pick a syntactically valid role ARN in *your* account for the Lake
  #    to fail to assume (the role does not need to exist yet)
  local probe_role="${CROSS_ACCOUNT_ROLE_ARN:-}"
  if [[ -z "$probe_role" ]]; then
    local acct
    acct=$(aws sts get-caller-identity --query Account --output text 2>/dev/null) \
      || die "need AWS credentials (aws sts get-caller-identity failed) or set CROSS_ACCOUNT_ROLE_ARN in config.env"
    probe_role="arn:aws:iam::${acct}:role/tidb-lake-integration-role-${AWS_REGION}"
  fi

  mkdir -p "$SQL_DIR"
  cat > "$SQL_DIR/00_probe.sql" <<EOF
-- Probe: expected to FAIL with STS AccessDenied that reveals the Lake caller
DROP STAGE IF EXISTS probe_stage;
DROP CONNECTION IF EXISTS probe_conn;
CREATE CONNECTION probe_conn
    STORAGE_TYPE = 's3'
    ROLE_ARN = '${probe_role}'
    EXTERNAL_ID = '${TIDB_EXTERNAL_ID}';
CREATE STAGE probe_stage
    URL = 's3://${S3_BUCKET}/${S3_PREFIX}/'
    CONNECTION = (CONNECTION_NAME = 'probe_conn');
LIST @probe_stage;
EOF
  log "Probe SQL written to sql/00_probe.sql"

  if [[ -z "${SQL_CLIENT:-}" ]]; then
    cat <<EOF
SQL_CLIENT is not set. Run sql/00_probe.sql against TiDB Lake yourself.
The LIST is EXPECTED TO FAIL; in the error find:
    User: arn:aws:sts::<ACCOUNT>:assumed-role/<ROLE>/reqsign
then set in config.env:
    TIDB_PRINCIPAL_ROLE_ARN="arn:aws:iam::<ACCOUNT>:root"
and continue with ./setup.sh iam
EOF
    return 0
  fi

  log "Running probe (the LIST is expected to fail)"
  local out sts_arn lake_acct
  out=$(eval "$SQL_CLIENT" < "$SQL_DIR/00_probe.sql" 2>&1 || true)
  echo "$out"
  sts_arn=$(grep -oE 'arn:aws:sts::[0-9]{12}:assumed-role/[A-Za-z0-9+=,.@_/-]+' <<<"$out" | head -1)
  [[ -n "$sts_arn" ]] || die "no assumed-role ARN found in the output above - inspect it manually"
  lake_acct=$(sed -E 's|arn:aws:sts::([0-9]{12}):.*|\1|' <<<"$sts_arn")

  TIDB_PRINCIPAL_ROLE_ARN="arn:aws:iam::${lake_acct}:root"
  persist_config TIDB_PRINCIPAL_ROLE_ARN "$TIDB_PRINCIPAL_ROLE_ARN"
  log "Lake caller:    $sts_arn"
  echo "Trust principal: $TIDB_PRINCIPAL_ROLE_ARN  (saved to config.env)"
  echo "External ID:     $TIDB_EXTERNAL_ID"
  echo "Next: ./setup.sh iam"
}

# ---------------------------------------------------------------------
# Step 1: CloudFormation IAM role
# ---------------------------------------------------------------------
cmd_iam() {
  command -v aws >/dev/null || die "aws CLI not found"
  [[ "$S3_BUCKET" != "YOUR_ACTUAL_BUCKET_NAME" ]] || die "edit S3_BUCKET in config.env first"
  [[ "$TIDB_EXTERNAL_ID" != "YOUR_EXTERNAL_ID_FROM_TIDB" ]] || die "edit TIDB_EXTERNAL_ID in config.env first"

  log "Deploying CloudFormation stack '$STACK_NAME' in $AWS_REGION"
  aws cloudformation deploy \
    --region "$AWS_REGION" \
    --stack-name "$STACK_NAME" \
    --template-file "$TEMPLATE" \
    --parameter-overrides \
      "S3BucketName=$S3_BUCKET" \
      "TiDBPrincipalRoleArn=$TIDB_PRINCIPAL_ROLE_ARN" \
      "TiDBExternalId=$TIDB_EXTERNAL_ID" \
    --capabilities CAPABILITY_NAMED_IAM

  ROLE_ARN=$(aws cloudformation describe-stacks \
    --region "$AWS_REGION" \
    --stack-name "$STACK_NAME" \
    --query "Stacks[0].Outputs[?OutputKey=='RoleARN'].OutputValue" \
    --output text)
  [[ -n "$ROLE_ARN" && "$ROLE_ARN" != "None" ]] || die "could not read RoleARN stack output"

  log "Role created: $ROLE_ARN"
  # Persist into config.env so gen/apply pick it up
  persist_config CROSS_ACCOUNT_ROLE_ARN "$ROLE_ARN"
  CROSS_ACCOUNT_ROLE_ARN="$ROLE_ARN"
  echo "Saved CROSS_ACCOUNT_ROLE_ARN into config.env"
  echo "NOTE: provide this Role ARN back to your TiDB Lake console setup if it asks for it."
}

# ---------------------------------------------------------------------
# Step 2: introspect every source table and write schema.d/<table>.env.
# Maps MySQL/TiDB column types to Lake DDL types (for TARGET_COLUMNS) and
# to the coarser cast types used in the Canal-JSON extraction
# (EXTRACT_COLUMNS); PRIMARY_KEYS comes from COLUMN_KEY='PRI'.
# ---------------------------------------------------------------------
map_lake_type() {
  local data_type="$1" column_type="$2" unsigned=""
  [[ "$column_type" == *unsigned* ]] && unsigned=" UNSIGNED"
  case "$data_type" in
    tinyint|smallint|mediumint|int)
                        DDL_TYPE="INT${unsigned}"    ; CAST_TYPE="INT" ;;
    bigint)             DDL_TYPE="BIGINT${unsigned}" ; CAST_TYPE="BIGINT" ;;
    decimal|numeric)    DDL_TYPE=$(tr '[:lower:]' '[:upper:]' <<<"${column_type% unsigned}")
                        CAST_TYPE="$DDL_TYPE" ;;
    float)              DDL_TYPE="FLOAT"             ; CAST_TYPE="FLOAT" ;;
    double)             DDL_TYPE="DOUBLE"            ; CAST_TYPE="DOUBLE" ;;
    boolean|bool)       DDL_TYPE="BOOLEAN"           ; CAST_TYPE="BOOLEAN" ;;
    char|varchar)       DDL_TYPE=$(tr '[:lower:]' '[:upper:]' <<<"$column_type")
                        CAST_TYPE="VARCHAR" ;;
    date)               DDL_TYPE="DATE"              ; CAST_TYPE="DATE" ;;
    datetime|timestamp) DDL_TYPE="TIMESTAMP"         ; CAST_TYPE="TIMESTAMP" ;;
    json)               DDL_TYPE="VARIANT"           ; CAST_TYPE="VARIANT" ;;
    binary|varbinary|tinyblob|blob|mediumblob|longblob)
                        DDL_TYPE="BINARY"            ; CAST_TYPE="BINARY" ;;
    # enum/set/time/year/bit/text family: Lake has no direct equivalent;
    # Canal-JSON carries them as strings, VARCHAR round-trips them safely
    *)                  DDL_TYPE="VARCHAR"           ; CAST_TYPE="VARCHAR" ;;
  esac
}

schema_one_table() {
  local t="$1"
  log "Introspecting ${SRC_SCHEMA}.${t} on the upstream TiDB"
  local rows
  rows=$(printf "SELECT column_name, data_type, column_type, is_nullable, column_key \
FROM information_schema.columns \
WHERE table_schema='%s' AND table_name='%s' ORDER BY ordinal_position;" \
           "$SRC_SCHEMA" "$t" \
         | eval "$SRC_SQL_CLIENT" \
         | awk -F'\t' 'tolower($1) != "column_name"')
  [[ -n "$rows" ]] || die "no columns returned for ${SRC_SCHEMA}.${t} - check SRC_TABLES and SRC_SQL_CLIENT"

  # column-name width for aligned DDL entries
  local name width=0 rest
  while IFS=$'\t' read -r name rest; do
    if [[ ${#name} -gt $width ]]; then width=${#name}; fi
  done <<<"$rows"

  local data_type column_type is_nullable column_key nullab
  local target_lines="" extract_lines="" pk_lines=""
  while IFS=$'\t' read -r name data_type column_type is_nullable column_key; do
    map_lake_type "$data_type" "$column_type"
    nullab="NULL"
    if [[ "$is_nullable" == "NO" ]]; then nullab="NOT NULL"; fi
    target_lines+=$(printf '  "%-*s %s %s"' "$width" "$name" "$DDL_TYPE" "$nullab")$'\n'
    extract_lines+=$(printf '  "%s:%s"' "$name" "$CAST_TYPE")$'\n'
    if [[ "$column_key" == "PRI" ]]; then
      pk_lines+=$(printf '  "%s"' "$name")$'\n'
    fi
  done <<<"$rows"

  [[ -n "$pk_lines" ]] \
    || die "${SRC_SCHEMA}.${t} has no PRIMARY KEY - the MERGE dedup needs one (hand-write schema.d/${t}.env)"

  cat > "${SCHEMA_DIR}/${t}.env" <<EOF
# Auto-generated by "./setup.sh schema" on $(date '+%Y-%m-%d %H:%M:%S')
# from ${SRC_SCHEMA}.${t} - do not edit; rerun the command to refresh.
TARGET_COLUMNS=(
${target_lines})
EXTRACT_COLUMNS=(
${extract_lines})
PRIMARY_KEYS=(
${pk_lines})
EOF
  echo "  wrote schema.d/${t}.env"
}

cmd_schema() {
  [[ -n "${SRC_SQL_CLIENT:-}" ]] \
    || die "set SRC_SQL_CLIENT in config.env (mysql command for the upstream TiDB, with -N -B)"
  [[ ${#SRC_TABLES[@]} -gt 0 ]] || die "SRC_TABLES is empty in config.env"

  mkdir -p "$SCHEMA_DIR"
  local t
  for t in "${SRC_TABLES[@]}"; do
    schema_one_table "$t"
  done
  log "Schema files for ${#SRC_TABLES[@]} table(s) in schema.d/"
  echo "Next: ./setup.sh gen"
}

# ---------------------------------------------------------------------
# SQL generation helpers (build table-specific SQL from the schema arrays
# loaded for the current table)
# ---------------------------------------------------------------------
build_sql_fragments() {
  [[ ${#EXTRACT_COLUMNS[@]} -gt 0 ]] || die "EXTRACT_COLUMNS is empty for this table"
  [[ ${#PRIMARY_KEYS[@]}    -gt 0 ]] || die "PRIMARY_KEYS is empty for this table"

  # Target table column DDL
  TARGET_COLS_DDL=$(printf '    %s,\n' "${TARGET_COLUMNS[@]}")
  TARGET_COLS_DDL=${TARGET_COLS_DDL%,}

  # Extraction: COALESCE(`data`[0]:col, `old`[0]:col)::TYPE AS col
  EXTRACT_SQL="" ; COL_LIST="" ; UPDATE_SET="" ; INSERT_VALS=""
  local entry col type
  for entry in "${EXTRACT_COLUMNS[@]}"; do
    col="${entry%%:*}" ; type="${entry##*:}"
    EXTRACT_SQL+="                COALESCE(\`data\`[0]:${col}, \`old\`[0]:${col})::${type} AS ${col},\n"
    COL_LIST+="${col}, "
    UPDATE_SET+="t.${col} = s.${col}, "
    INSERT_VALS+="s.${col}, "
  done
  EXTRACT_SQL=${EXTRACT_SQL%,\\n}
  COL_LIST=${COL_LIST%, }
  UPDATE_SET=${UPDATE_SET%, }
  INSERT_VALS=${INSERT_VALS%, }

  # MERGE ON condition + dedup partition from primary keys
  ON_COND="" ; PK_LIST=""
  local pk
  for pk in "${PRIMARY_KEYS[@]}"; do
    ON_COND+="t.${pk} = s.${pk} AND "
    PK_LIST+="${pk}, "
  done
  ON_COND=${ON_COND% AND }
  PK_LIST=${PK_LIST%, }
}

# Append the per-table objects (stage, raw, target, stream, tasks) for one
# table to sql/01_setup.sql
gen_table_setup() {
  local t="$1"
  set_table_names "$t"
  load_table_schema "$t"
  build_sql_fragments
  local stage_url="s3://${S3_BUCKET}/${S3_PREFIX}/${SRC_SCHEMA}/${t}/"

  cat >> "$SQL_DIR/01_setup.sql" <<EOF

-- ================= table: ${SRC_SCHEMA}.${t} =================

-- Step 2: external stage over this table's changefeed prefix
CREATE STAGE IF NOT EXISTS ${STAGE_NAME}
    URL = '${stage_url}'
    CONNECTION = (CONNECTION_NAME = '${CONNECTION_NAME}');

-- Step 3: raw staging table (Canal-JSON structure, one row per CDC event)
CREATE TABLE IF NOT EXISTS ${LAKE_DATABASE}.${RAW_TABLE} (
    \`id\`        INT          NULL,
    \`database\`  VARCHAR      NULL,
    \`table\`     VARCHAR      NULL,
    \`pkNames\`   VARIANT      NULL,
    \`isDdl\`     BOOLEAN      NULL,
    \`type\`      VARCHAR      NULL,   -- INSERT / UPDATE / DELETE
    \`es\`        BIGINT       NULL,   -- TiDB event timestamp
    \`ts\`        BIGINT       NULL,   -- TiCDC processing timestamp
    \`sql\`       VARCHAR      NULL,
    \`sqlType\`   VARIANT      NULL,
    \`mysqlType\` VARIANT      NULL,
    \`data\`      VARIANT      NULL,   -- row data after the change
    \`old\`       VARIANT      NULL    -- row data before the change (null for INSERT)
);

-- Step 4: target table (same name and schema as the TiDB source table)
CREATE TABLE IF NOT EXISTS ${LAKE_DATABASE}.${TARGET_TABLE} (
${TARGET_COLS_DDL}
);

-- Step 5: append-only stream on the raw table
CREATE STREAM IF NOT EXISTS ${LAKE_DATABASE}.${STREAM_NAME}
    ON TABLE ${LAKE_DATABASE}.${RAW_TABLE}
    APPEND_ONLY = true;

-- Step 6: Task 1 - load Canal-JSON files from S3 into the raw table
CREATE TASK IF NOT EXISTS ${TASK_LOAD}
    WAREHOUSE = '${LAKE_WAREHOUSE}'
    SCHEDULE = ${LOAD_SCHEDULE}
    SUSPEND_TASK_AFTER_NUM_FAILURES = 3
AS
    COPY INTO ${LAKE_DATABASE}.${RAW_TABLE}
    FROM @${STAGE_NAME}
    -- only TiCDC data files; excludes meta/schema_*.json which is
    -- pretty-printed JSON and breaks NDJSON parsing (ON_ERROR=abort)
    PATTERN = '.*/CDC[0-9]+\\.json'
    FILE_FORMAT = (
        TYPE = NDJSON,
        MISSING_FIELD_AS = NULL
    )
    PURGE = true;

-- Step 7: Task 2 - consume the stream and MERGE into the target table
CREATE TASK IF NOT EXISTS ${TASK_MERGE}
    WAREHOUSE = '${LAKE_WAREHOUSE}'
    AFTER '${TASK_LOAD}'
    WHEN STREAM_STATUS('${LAKE_DATABASE}.${STREAM_NAME}') = TRUE
    SUSPEND_TASK_AFTER_NUM_FAILURES = 3
AS
    MERGE INTO ${LAKE_DATABASE}.${TARGET_TABLE} AS t
    USING (
        SELECT * FROM (
            SELECT
$(printf '%b' "$EXTRACT_SQL"),
                \`type\`  AS _action,
                \`es\`    AS _es,   -- TiDB commit ts; \`ts\` is identical across one flush batch
                \`ts\`    AS _ts
            FROM ${LAKE_DATABASE}.${STREAM_NAME}
            WHERE \`isDdl\` = false OR \`isDdl\` IS NULL
        )
        QUALIFY ROW_NUMBER() OVER (PARTITION BY ${PK_LIST} ORDER BY _es DESC, _ts DESC) = 1
    ) AS s
    ON ${ON_COND}
    WHEN MATCHED AND s._action = 'DELETE' THEN DELETE
    WHEN MATCHED AND s._action != 'DELETE' THEN
        UPDATE SET ${UPDATE_SET}
    WHEN NOT MATCHED AND s._action != 'DELETE' THEN
        INSERT (${COL_LIST}) VALUES (${INSERT_VALS});
EOF
}

# ---------------------------------------------------------------------
# Steps 3-7: generate SQL files (loop over SRC_TABLES)
# ---------------------------------------------------------------------
cmd_gen() {
  [[ ${#SRC_TABLES[@]} -gt 0 ]] || die "SRC_TABLES is empty in config.env"
  mkdir -p "$SQL_DIR"
  local role_arn="${CROSS_ACCOUNT_ROLE_ARN:-<RUN ./setup.sh iam FIRST, or paste role ARN in config.env>}"

  log "Generating SQL into $SQL_DIR for ${#SRC_TABLES[@]} table(s): ${SRC_TABLES[*]}"

  cat > "$SQL_DIR/01_setup.sql" <<EOF
-- =====================================================================
-- TiDB CDC -> TiDB Lake replication for: ${SRC_TABLES[*]} (schema ${SRC_SCHEMA})
-- Generated by setup.sh on $(date '+%Y-%m-%d %H:%M:%S')
-- =====================================================================

-- Clean up probe leftovers if the AccessDenied discovery path was used
DROP STAGE IF EXISTS probe_stage;
DROP CONNECTION IF EXISTS probe_conn;

-- The database holding every object below (idempotent)
CREATE DATABASE IF NOT EXISTS ${LAKE_DATABASE};

-- Shared S3 connection (one per pipeline, reused by every table's stage)
CREATE CONNECTION IF NOT EXISTS ${CONNECTION_NAME}
    STORAGE_TYPE = 's3'
    ROLE_ARN = '${role_arn}'
    EXTERNAL_ID = '${TIDB_EXTERNAL_ID}'
    REGION = '${AWS_REGION}';
EOF

  cat > "$SQL_DIR/02_start.sql" <<EOF
-- Start each downstream (merge) task first so it is ready before its root
-- (load) task schedules
EOF
  cat > "$SQL_DIR/03_stop.sql" <<EOF
-- Stop each root (load) task first, then its downstream (merge) task
EOF
  cat > "$SQL_DIR/04_status.sql" <<EOF
SHOW TASKS;
SELECT * FROM TASK_HISTORY() ORDER BY scheduled_time DESC LIMIT 20;
EOF
  cat > "$SQL_DIR/99_teardown.sql" <<EOF
-- Full teardown (destructive - run manually, never automated)
EOF
  # Full-initialization files: one self-contained sql/init/<table>.sql each
  local INIT_DIR="$SQL_DIR/init" snap_conn=""
  rm -rf "$INIT_DIR"                   # don't leave stale per-table files behind
  rm -f "$SQL_DIR/05_snapshot.sql"     # pre-init layout, superseded by sql/init/
  if [[ -n "${SNAPSHOT_S3_URI:-}" ]]; then
    mkdir -p "$INIT_DIR"
    if [[ -n "${SNAPSHOT_ACCESS_KEY_ID:-}" ]]; then
      snap_conn="CONNECTION = (
    ACCESS_KEY_ID = '${SNAPSHOT_ACCESS_KEY_ID}',
    SECRET_ACCESS_KEY = '${SNAPSHOT_SECRET_ACCESS_KEY}'
)"
    else
      # no keys given: reuse the kit's role-based connection (created by
      # 01_setup.sql, and the dump must live where that role can read)
      snap_conn="CONNECTION = (CONNECTION_NAME = '${CONNECTION_NAME}')"
    fi
  fi

  local t
  for t in "${SRC_TABLES[@]}"; do
    gen_table_setup "$t"   # sets the per-table names used below too

    cat >> "$SQL_DIR/02_start.sql" <<EOF
ALTER TASK ${TASK_MERGE} RESUME;
ALTER TASK ${TASK_LOAD} RESUME;
EOF

    cat >> "$SQL_DIR/03_stop.sql" <<EOF
ALTER TASK ${TASK_LOAD} SUSPEND;
ALTER TASK ${TASK_MERGE} SUSPEND;
EOF

    cat >> "$SQL_DIR/04_status.sql" <<EOF
SELECT COUNT(*) AS raw_rows_${t} FROM ${LAKE_DATABASE}.${RAW_TABLE};
SELECT COUNT(*) AS target_rows_${t} FROM ${LAKE_DATABASE}.${TARGET_TABLE};
SELECT * FROM ${LAKE_DATABASE}.${STREAM_NAME} LIMIT 10;
EOF

    cat >> "$SQL_DIR/99_teardown.sql" <<EOF
ALTER TASK ${TASK_LOAD} SUSPEND;
ALTER TASK ${TASK_MERGE} SUSPEND;
DROP TASK IF EXISTS ${TASK_MERGE};
DROP TASK IF EXISTS ${TASK_LOAD};
DROP STREAM IF EXISTS ${LAKE_DATABASE}.${STREAM_NAME};
DROP TABLE IF EXISTS ${LAKE_DATABASE}.${RAW_TABLE};
DROP TABLE IF EXISTS ${LAKE_DATABASE}.${TARGET_TABLE};
DROP STAGE IF EXISTS ${STAGE_NAME};
EOF

    if [[ -n "${SNAPSHOT_S3_URI:-}" ]]; then
      cat > "$INIT_DIR/${t}.sql" <<EOF
-- Full initialization of ${LAKE_DATABASE}.${TARGET_TABLE}: create the
-- database and target table, then bulk-load the customer-exported dump
-- from ${SNAPSHOT_S3_URI%/}/${t}/. Self-contained per table - run them
-- all via "./setup.sh snapshot" or one at a time by hand; always BEFORE
-- 02_start.sql. Needs the shared connection from 01_setup.sql unless
-- SNAPSHOT_ACCESS_KEY_ID is set. COPY INTO skips files it has already
-- loaded, so rerunning after a partial failure is safe.
CREATE DATABASE IF NOT EXISTS ${LAKE_DATABASE};

CREATE TABLE IF NOT EXISTS ${LAKE_DATABASE}.${TARGET_TABLE} (
${TARGET_COLS_DDL}
);

COPY INTO ${LAKE_DATABASE}.${TARGET_TABLE}
FROM '${SNAPSHOT_S3_URI%/}/${t}/'
${snap_conn}
PATTERN = '${SNAPSHOT_PATTERN}'
FILE_FORMAT = (
    TYPE = '${SNAPSHOT_FILE_TYPE}'
);

SELECT COUNT(*) AS init_rows_${t} FROM ${LAKE_DATABASE}.${TARGET_TABLE};
EOF
    fi
  done

  # the shared connection goes last in the teardown, after all stages
  cat >> "$SQL_DIR/99_teardown.sql" <<EOF
DROP CONNECTION IF EXISTS ${CONNECTION_NAME};
EOF

  echo "Generated:"
  ls -1 "$SQL_DIR" | grep -v '^init$' | sed 's/^/  sql\//'
  if [[ -d "$INIT_DIR" ]]; then
    ls -1 "$INIT_DIR" | sed 's/^/  sql\/init\//'
  fi
}

# ---------------------------------------------------------------------
# Run SQL through the configured client
# ---------------------------------------------------------------------
run_sql_file() {
  local file="$1"
  [[ -f "$file" ]] || die "$file not found - run './setup.sh gen' first"
  if [[ -z "${SQL_CLIENT:-}" ]]; then
    echo "SQL_CLIENT is not set in config.env."
    echo "Run this file manually against TiDB Lake: $file"
    return 0
  fi
  log "Executing $(basename "$file") via SQL_CLIENT"
  eval "$SQL_CLIENT" < "$file"
}

cmd_snapshot() {
  [[ -n "${SNAPSHOT_S3_URI:-}" ]] \
    || die "set SNAPSHOT_S3_URI in config.env, then rerun './setup.sh gen' first"
  local t f
  for t in "${SRC_TABLES[@]}"; do
    f="$SQL_DIR/init/${t}.sql"
    [[ -f "$f" ]] || die "$f not found - rerun './setup.sh gen' first"
    run_sql_file "$f"
  done
}

cmd_apply()  { run_sql_file "$SQL_DIR/01_setup.sql"; }
cmd_start()  { run_sql_file "$SQL_DIR/02_start.sql"; }
cmd_stop()   { run_sql_file "$SQL_DIR/03_stop.sql"; }
cmd_status() { run_sql_file "$SQL_DIR/04_status.sql"; }

cmd_all() {
  cmd_iam
  # reload config so gen sees the persisted role ARN
  source "$CONFIG"
  if [[ -n "${SRC_SQL_CLIENT:-}" ]]; then
    cmd_schema
  fi
  cmd_gen
  cmd_apply
  if [[ -n "${SNAPSHOT_S3_URI:-}" ]]; then
    cmd_snapshot
  fi
  cmd_start
  log "Done. Insert/update/delete rows in ${SRC_SCHEMA}.{${SRC_TABLES[*]}} on TiDB and watch the Lake tables follow."
}

case "${1:-}" in
  check)    cmd_check ;;
  probe)    cmd_probe ;;
  iam)      cmd_iam ;;
  schema)   cmd_schema ;;
  gen)      cmd_gen ;;
  apply)    cmd_apply ;;
  snapshot) cmd_snapshot ;;
  start)    cmd_start ;;
  stop)     cmd_stop ;;
  status)   cmd_status ;;
  all)      cmd_all ;;
  *)
    sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'
    exit 1
    ;;
esac
