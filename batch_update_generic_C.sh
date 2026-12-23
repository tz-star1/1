#!/usr/bin/env bash
# Repeatedly update pending rows in bounded, deterministic batches.
# Supports any number of ordinary PRIMARY KEY columns and their native MySQL types.
# No key values are copied into Bash; therefore no tuple-cursor serialization is needed.

set -Eeuo pipefail

# ============================== EDIT THIS BLOCK ==============================
DEFAULTS_FILE="${DEFAULTS_FILE:-$HOME/.my.cnf}"
DB="${DB:-your_database}"
TBL="${TBL:-your_table}"
COL="${COL:-your_column}"

# TARGET_SQL must be a valid, type-correct MySQL expression representing a FIXED value.
# Examples:
#   text:    _utf8mb4 X'70726F636573736564'                # "processed"
#   integer: 9223372036854775807
#   decimal: 123.4500
#   date:    CAST(_utf8mb4 X'323032362D31322D3231' AS DATE)
#   NULL:    NULL
TARGET_SQL="${TARGET_SQL:-}"

BATCH_SIZE="${BATCH_SIZE:-1000}"
SLEEP_SECONDS="${SLEEP_SECONDS:-0.2}"
CONNECT_TIMEOUT="${CONNECT_TIMEOUT:-10}"
TABLE_QUIESCED="${TABLE_QUIESCED:-NO}"  # YES only after stopping all external writers/jobs
TRIGGERS_VERIFIED="${TRIGGERS_VERIFIED:-NO}" # YES only after DBA confirms no relevant triggers
# =============================================================================

say() { printf '[%s] %s\n' "$(date '+%F %T')" "$*" >&2; }
die() { say "FATAL: $*"; exit 1; }

valid_identifier() { [[ "$1" =~ ^[A-Za-z_][A-Za-z0-9_\$]*$ ]]; }

for name in DB TBL COL; do
    value="${!name}"
    [[ -n "$value" ]] || die "$name is required"
    valid_identifier "$value" || die "unsupported identifier in $name: $value"
done

[[ -n "$TARGET_SQL" ]] || die "set TARGET_SQL to a type-correct MySQL literal/expression"
[[ "$TARGET_SQL" != *';'* ]] || die "TARGET_SQL must be one expression, without a semicolon"
[[ "$BATCH_SIZE" =~ ^[1-9][0-9]*$ ]] || die "BATCH_SIZE must be a positive integer"
[[ "$SLEEP_SECONDS" =~ ^[0-9]+([.][0-9]+)?$ ]] || die "SLEEP_SECONDS must be a non-negative number"
[[ "$CONNECT_TIMEOUT" =~ ^[1-9][0-9]*$ ]] || die "CONNECT_TIMEOUT must be a positive integer"
[[ "$TABLE_QUIESCED" == YES ]] || die "stop all writes/jobs affecting $DB.$TBL, then set TABLE_QUIESCED=YES"
[[ "$TRIGGERS_VERIFIED" == YES ]] || die "have a DBA verify that no trigger can alter this table/update result, then set TRIGGERS_VERIFIED=YES"
[[ -r "$DEFAULTS_FILE" ]] || die "cannot read $DEFAULTS_FILE"
command -v mysql >/dev/null 2>&1 || die "mysql client not found"

# Identifiers are restricted above, so these metadata string literals are safe.
DB_LIT="'$DB'"
TBL_LIT="'$TBL'"

# Every mysql invocation gets a clean, predictable session. Each UPDATE is one
# statement with autocommit enabled; this also works on non-transactional engines.
mysql_run() {
    {
        cat <<'SQL'
SET SESSION autocommit = 1;
SET SESSION sql_select_limit = DEFAULT;
SET SESSION max_join_size = DEFAULT;
SET SESSION sql_big_selects = 1;
SET SESSION sql_safe_updates = 0;
SET SESSION sql_mode = IF(
    FIND_IN_SET('STRICT_ALL_TABLES', @@SESSION.sql_mode),
    @@SESSION.sql_mode,
    CONCAT_WS(',', NULLIF(@@SESSION.sql_mode, ''), 'STRICT_ALL_TABLES')
);
SQL
        cat
    } | mysql \
        --defaults-file="$DEFAULTS_FILE" \
        --connect-timeout="$CONNECT_TIMEOUT" \
        --default-character-set=utf8mb4 \
        --batch --skip-column-names --skip-force \
        "$DB"
}

# Run only one copy manually at a time; do not start another sweep concurrently.

say "Preflight: $DB.$TBL"

if ! TABLE_META="$(mysql_run <<SQL
SELECT TABLE_TYPE, COALESCE(ENGINE, '')
FROM information_schema.TABLES
WHERE TABLE_SCHEMA = $DB_LIT AND TABLE_NAME = $TBL_LIT;
SQL
)"; then
    die "cannot read table metadata / connect to MySQL"
fi
IFS=$'\t' read -r TABLE_TYPE ENGINE <<< "$TABLE_META"
[[ "${TABLE_TYPE:-}" == BASE\ TABLE ]] || die "$DB.$TBL is missing or is not a base table"
[[ -n "${ENGINE:-}" ]] || die "storage engine is unknown; refusing to continue"

# Discover every PRIMARY KEY column in key order. This supports 1, 2, 3, or
# more key parts, regardless of whether they are CHAR, VARCHAR, INT, BIGINT, etc.
if ! PK_RAW="$(mysql_run <<SQL
SELECT COALESCE(COLUMN_NAME, '')
FROM information_schema.STATISTICS
WHERE TABLE_SCHEMA = $DB_LIT
  AND TABLE_NAME = $TBL_LIT
  AND INDEX_NAME = 'PRIMARY'
ORDER BY SEQ_IN_INDEX;
SQL
)"; then
    die "cannot inspect primary-key metadata"
fi
[[ -n "$PK_RAW" ]] || die "table has no ordinary PRIMARY KEY; refusing to guess row identity"

mapfile -t PK_COLS <<< "$PK_RAW"
ORDER_BY=""
for pk in "${PK_COLS[@]}"; do
    [[ -n "$pk" ]] || die "functional/unknown PRIMARY KEY part; not supported by this simple template"
    valid_identifier "$pk" || die "unsupported PRIMARY KEY column name: $pk"
    [[ "${pk,,}" != "${COL,,}" ]] || die "target column $COL is part of the PRIMARY KEY"
    if [[ -n "$ORDER_BY" ]]; then ORDER_BY+=", "; fi
    ORDER_BY+="\`$pk\` ASC"
done

# Verify that the target column exists and is not generated.
if ! COL_META="$(mysql_run <<SQL
SELECT COLUMN_NAME, DATA_TYPE, IS_NULLABLE,
       IF(GENERATION_EXPRESSION IS NULL OR GENERATION_EXPRESSION = '', 'NO', 'YES')
FROM information_schema.COLUMNS
WHERE TABLE_SCHEMA = $DB_LIT
  AND TABLE_NAME = $TBL_LIT
  AND LOWER(COLUMN_NAME) = LOWER('$COL');
SQL
)"; then
    die "cannot inspect target-column metadata"
fi
[[ -n "$COL_META" && "$COL_META" != *$'\n'* ]] || die "target column $COL does not exist or metadata is ambiguous"
IFS=$'\t' read -r COL_ACTUAL COL_TYPE COL_NULLABLE COL_GENERATED <<< "$COL_META"
[[ "${COL_GENERATED:-YES}" == NO ]] || die "$COL_ACTUAL is generated and cannot be updated directly"
valid_identifier "$COL_ACTUAL" || die "unsupported target column name: $COL_ACTUAL"

# Reject visible triggers. IMPORTANT: MySQL only exposes trigger metadata to
# accounts with sufficient TRIGGER privilege. Have a DBA confirm trigger absence;
# a zero count from an underprivileged account is not proof that none exist.
if ! TRIGGER_COUNT="$(mysql_run <<SQL
SELECT COUNT(*)
FROM information_schema.TRIGGERS
WHERE TRIGGER_SCHEMA = $DB_LIT AND EVENT_OBJECT_TABLE = $TBL_LIT;
SQL
)"; then
    die "cannot inspect triggers; have a DBA verify them before running"
fi
[[ "$TRIGGER_COUNT" =~ ^[0-9]+$ ]] || die "unexpected trigger metadata result"
[[ "$TRIGGER_COUNT" == 0 ]] || die "$TRIGGER_COUNT trigger(s) exist; inspect/remove or explicitly redesign for their effects"

Q_TABLE="\`$DB\`.\`$TBL\`"
Q_COL="\`$COL_ACTUAL\`"
PENDING="NOT ($Q_COL <=> ($TARGET_SQL))"

say "Table engine: $ENGINE (InnoDB is not required)"
say "Primary key order: ${PK_COLS[*]}"
say "Target: $COL_ACTUAL ($COL_TYPE); batch size: $BATCH_SIZE"
say "Starting repeated pending-row updates; no cursor or OFFSET is used"

BATCH_NO=0
TOTAL_UPDATED=0

while :; do
    # UPDATE's single-table ORDER BY/LIMIT selects a deterministic subset of
    # currently pending rows. After a successful assignment those rows no
    # longer satisfy PENDING, so the next iteration cannot skip them by cursor.
    if ! AFFECTED="$(mysql_run <<SQL
UPDATE $Q_TABLE
SET $Q_COL = ($TARGET_SQL)
WHERE $PENDING
ORDER BY $ORDER_BY
LIMIT $BATCH_SIZE;
SELECT ROW_COUNT();
SQL
)"; then
        die "UPDATE failed in batch $((BATCH_NO + 1)); no cursor exists. Fix the error and rerun from the beginning"
    fi

    [[ "$AFFECTED" =~ ^[0-9]+$ ]] || die "unexpected ROW_COUNT result: '$AFFECTED'"

    if (( AFFECTED == 0 )); then
        if ! REMAINING="$(mysql_run <<SQL
SELECT COUNT(*) FROM $Q_TABLE WHERE $PENDING;
SQL
)"; then
            die "final verification query failed; completion is unproven"
        fi
        [[ "$REMAINING" =~ ^[0-9]+$ ]] || die "unexpected verification result: '$REMAINING'"
        [[ "$REMAINING" == 0 ]] || die "$REMAINING row(s) remain pending; update made no progress. Fix the cause and rerun"
        break
    fi

    BATCH_NO=$((BATCH_NO + 1))
    TOTAL_UPDATED=$((TOTAL_UPDATED + AFFECTED))
    say "batch $BATCH_NO: $AFFECTED row(s) changed; total=$TOTAL_UPDATED"
    sleep "$SLEEP_SECONDS"
done

say "VERIFIED: zero rows differ from TARGET_SQL"
say "Completed: $BATCH_NO batch(es), $TOTAL_UPDATED row(s) changed; engine=$ENGINE"
say "Keep external writes paused until this script exits"
