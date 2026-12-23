#!/usr/bin/env bash
#
# update_column_batched.sh
#
# Batch-update one column across any BASE TABLE (InnoDB, MyISAM, etc.) by
# auto-discovering its 1..N-column PRIMARY KEY in exact index order.
#
# PRECONDITION:
#   Pause ALL external writes, deletes, PK updates, triggers, and DDL on the
#   target table until the script finishes (mandatory for non-InnoDB and for
#   zero-miss keyset coverage).
#
set -Eeuo pipefail
(( BASH_VERSINFO[0] >= 4 )) || { printf 'FATAL: Bash 4.0+ required\n' >&2; exit 1; }

# ============================== EDIT THIS BLOCK ==============================
DEFAULTS_FILE="${DEFAULTS_FILE:-$HOME/.my.cnf}"
DB="${DB:-}"
TBL="${TBL:-}"
COL="${COL:-}"
VAL="${VAL:-}"
VAL_IS_NULL="${VAL_IS_NULL:-0}"                 # 1 => SET col = NULL
BATCH_SIZE="${BATCH_SIZE:-1000}"
SLEEP_SECONDS="${SLEEP_SECONDS:-0.2}"
CONNECT_TIMEOUT="${CONNECT_TIMEOUT:-10}"
LOCK_FILE="${LOCK_FILE:-}"
ALLOW_NO_LOCK="${ALLOW_NO_LOCK:-NO}"
WRITES_PAUSED="${WRITES_PAUSED:-NO}"            # must be YES after stopping writes
# =============================================================================

say() { printf '[%s] %s\n' "$(date '+%F %T')" "$*" >&2; }
die() { say "FATAL: $*"; exit 1; }
valid_id() { [[ "$1" =~ ^[A-Za-z_][A-Za-z0-9_\$]*$ ]]; }

for name in DB TBL COL; do
  [[ -n "${!name}" ]] || die "$name must be set"
  valid_id "${!name}" || die "unsafe identifier in $name: '${!name}'"
done
[[ -r "$DEFAULTS_FILE" ]] || die "cannot read $DEFAULTS_FILE"
for cmd in mysql od tr; do command -v "$cmd" >/dev/null 2>&1 || die "$cmd not found"; done
[[ "$BATCH_SIZE" =~ ^[1-9][0-9]*$ ]] || die "BATCH_SIZE must be a positive integer"
[[ "$SLEEP_SECONDS" =~ ^[0-9]+([.][0-9]+)?$ ]] || die "SLEEP_SECONDS must be >= 0"
[[ "$CONNECT_TIMEOUT" =~ ^[1-9][0-9]*$ ]] || die "CONNECT_TIMEOUT must be a positive integer"
[[ "$VAL_IS_NULL" == 0 || "$VAL_IS_NULL" == 1 ]] || die "VAL_IS_NULL must be 0 or 1"
[[ "$WRITES_PAUSED" == YES ]] || die "stop all external writes to $DB.$TBL, then set WRITES_PAUSED=YES"

if command -v flock >/dev/null 2>&1 && command -v id >/dev/null 2>&1; then
  [[ -n "$LOCK_FILE" ]] || LOCK_FILE="${TMPDIR:-/tmp}/update_column_batched.${DB}.${TBL}.$(id -u).lock"
  exec 9>"$LOCK_FILE" || die "cannot open lock file: $LOCK_FILE"
  flock -n 9 || die "another run holds $LOCK_FILE"
else
  [[ "$ALLOW_NO_LOCK" == YES ]] || die "flock not found; set ALLOW_NO_LOCK=YES after confirming no concurrent run"
fi

BATCH_NO=0
TOTAL_UPDATED=0
trap 'say "interrupted after batch $BATCH_NO ($TOTAL_UPDATED row(s) changed); keep writes paused and rerun from start"; exit 130' INT TERM

mysql_run() {
  {
    cat <<'SQL'
SET SESSION sql_select_limit = DEFAULT;
SET SESSION max_join_size = DEFAULT;
SET SESSION sql_safe_updates = 0;
SET SESSION sql_mode = IF(
  FIND_IN_SET('STRICT_ALL_TABLES', @@SESSION.sql_mode),
  @@SESSION.sql_mode,
  CONCAT_WS(',', NULLIF(@@SESSION.sql_mode, ''), 'STRICT_ALL_TABLES')
);
SQL
    cat
  } | mysql --defaults-file="$DEFAULTS_FILE" --connect-timeout="$CONNECT_TIMEOUT" \
      --default-character-set=utf8mb4 --batch --skip-column-names --skip-force "$DB"
}

DB_LIT="'$DB'"; TBL_LIT="'$TBL'"; COL_LIT="'${COL,,}'"
say "Preflight: $DB.$TBL"

# 1) Table & engine capability (works for InnoDB, MyISAM, MEMORY, etc.)
TABLE_META="$(mysql_run <<SQL
SELECT t.TABLE_TYPE, COALESCE(t.ENGINE, ''), COALESCE(e.TRANSACTIONS, 'NO')
FROM information_schema.TABLES AS t
LEFT JOIN information_schema.ENGINES AS e ON e.ENGINE = t.ENGINE
WHERE t.TABLE_SCHEMA = $DB_LIT AND t.TABLE_NAME = $TBL_LIT;
SQL
)" || die "cannot read table metadata"
[[ -n "${TABLE_META:-}" && "$TABLE_META" != *$'\n'* ]] || die "$DB.$TBL is missing"
IFS=$'\t' read -r TABLE_TYPE ENGINE HAS_TXN <<< "$TABLE_META"
[[ "$TABLE_TYPE" == 'BASE TABLE' ]] || die "$DB.$TBL is '$TABLE_TYPE', not a BASE TABLE"

if [[ "$ENGINE" == 'InnoDB' ]]; then
  TX_START="SET SESSION TRANSACTION ISOLATION LEVEL REPEATABLE READ; START TRANSACTION WITH CONSISTENT SNAPSHOT;"
  TX_COMMIT="COMMIT;"
elif [[ "$HAS_TXN" == 'YES' ]]; then
  TX_START="START TRANSACTION;"
  TX_COMMIT="COMMIT;"
else
  TX_START=""
  TX_COMMIT=""
  say "WARNING: engine '$ENGINE' is non-transactional; ensure external writes stay strictly paused"
fi

# 2) Auto-discover PRIMARY KEY columns in exact index order
PK_META="$(mysql_run <<SQL
SELECT
  s.COLUMN_NAME,
  c.DATA_TYPE,
  c.IS_NULLABLE,
  COALESCE(c.CHARACTER_SET_NAME, '-'),
  IF(s.SUB_PART IS NULL, 'NO', 'YES')
FROM information_schema.STATISTICS AS s
JOIN information_schema.COLUMNS AS c
  ON c.TABLE_SCHEMA = s.TABLE_SCHEMA
 AND c.TABLE_NAME = s.TABLE_NAME
 AND c.COLUMN_NAME = s.COLUMN_NAME
WHERE s.TABLE_SCHEMA = $DB_LIT
  AND s.TABLE_NAME = $TBL_LIT
  AND s.INDEX_NAME = 'PRIMARY'
ORDER BY s.SEQ_IN_INDEX ASC;
SQL
)" || die "cannot inspect PRIMARY KEY"

declare -a PK_NAMES=() PK_KEYS=() PK_TYPES=() PK_CHARSETS=() CUR_VALS=()
HAS_PREFIX_PK=0
while IFS=$'\t' read -r cname dtype nullable charset is_prefix; do
  [[ -n "${cname:-}" ]] || continue
  [[ "$cname" =~ ^[A-Za-z0-9_\$-]+$ ]] || die "unsupported PK column name: '$cname'"
  [[ "$nullable" == 'NO' ]] || die "PK column '$cname' is NULLABLE"
  dtype="${dtype,,}"
  case "$dtype" in
    tinyint|smallint|mediumint|int|bigint|year|decimal|numeric|bit|\
    date|datetime|timestamp|time|\
    char|varchar|tinytext|text|mediumtext|longtext|\
    binary|varbinary|tinyblob|blob|mediumblob|longblob) ;;
    *) die "PK column '$cname' uses '$dtype', which cannot guarantee exact keyset round-trip" ;;
  esac
  if [[ "$dtype" =~ ^(char|varchar|tinytext|text|mediumtext|longtext)$ ]]; then
    [[ "$charset" =~ ^[A-Za-z0-9_]+$ ]] || die "unexpected charset '$charset' on PK column '$cname'"
  fi
  [[ "$is_prefix" == 'YES' ]] && HAS_PREFIX_PK=1
  PK_NAMES+=("$cname")
  PK_KEYS+=("${cname,,}")
  PK_TYPES+=("$dtype")
  PK_CHARSETS+=("$charset")
done <<< "$PK_META"

PK_COUNT="${#PK_NAMES[@]}"
(( PK_COUNT >= 1 )) || die "$DB.$TBL has no PRIMARY KEY; cannot sweep safely without skipping duplicates"
(( HAS_PREFIX_PK == 0 )) || say "WARNING: prefix PK detected; order is preserved but batch lookups may be slower"

# 3) Target column metadata & type-safe literal
COL_META="$(mysql_run <<SQL
SELECT
  COLUMN_NAME,
  DATA_TYPE,
  IS_NULLABLE,
  IF(GENERATION_EXPRESSION IS NULL OR GENERATION_EXPRESSION = '', 'NO', 'YES')
FROM information_schema.COLUMNS
WHERE TABLE_SCHEMA = $DB_LIT AND TABLE_NAME = $TBL_LIT AND LOWER(COLUMN_NAME) = $COL_LIT;
SQL
)" || die "cannot read target column metadata"
[[ -n "${COL_META:-}" && "$COL_META" != *$'\n'* ]] || die "target column '$COL' does not exist"
IFS=$'\t' read -r COL_ACTUAL COL_DTYPE COL_NULLABLE COL_GEN <<< "$COL_META"
COL_DTYPE="${COL_DTYPE,,}"
[[ "$COL_GEN" == 'NO' ]] || die "$COL is a generated column"
for k in "${PK_KEYS[@]}"; do
  [[ "$k" != "${COL_ACTUAL,,}" ]] || die "target column '$COL' is part of the PRIMARY KEY"
done
[[ "$VAL_IS_NULL" == 0 || "$COL_NULLABLE" == 'YES' ]] || die "$COL is NOT NULL; VAL_IS_NULL=1 is invalid"

if [[ "$VAL_IS_NULL" == 1 ]]; then
  TARGET_SQL='NULL'
else
  case "$COL_DTYPE" in
    tinyint|smallint|mediumint|int|bigint)
      [[ "$VAL" =~ ^-?[0-9]+$ ]] || die "$COL ($COL_DTYPE) requires an integer VAL"
      TARGET_SQL="$VAL" ;;
    decimal|numeric)
      [[ "$VAL" =~ ^-?[0-9]+([.][0-9]+)?$ ]] || die "$COL ($COL_DTYPE) requires a decimal VAL"
      TARGET_SQL="$VAL" ;;
    float|double)
      [[ "$VAL" =~ ^-?[0-9]+([.][0-9]+)?([eE][+-]?[0-9]+)?$ ]] || die "$COL ($COL_DTYPE) requires a numeric VAL"
      TARGET_SQL="$VAL" ;;
    bit)
      [[ "$VAL" =~ ^[0-9]+$ ]] || die "$COL (bit) requires a non-negative integer VAL"
      TARGET_SQL="$VAL" ;;
    binary|varbinary|tinyblob|blob|mediumblob|longblob)
      TARGET_SQL="X'$(printf '%s' "$VAL" | od -An -v -tx1 | tr -d '[:space:]')'" ;;
    *)
      TARGET_SQL="_utf8mb4 X'$(printf '%s' "$VAL" | od -An -v -tx1 | tr -d '[:space:]')'" ;;
  esac
fi

# 4) Reject triggers
TRIGGER_COUNT="$(mysql_run <<SQL
SELECT COUNT(*) FROM information_schema.TRIGGERS
WHERE EVENT_OBJECT_SCHEMA = $DB_LIT AND EVENT_OBJECT_TABLE = $TBL_LIT;
SQL
)" || die "cannot inspect triggers"
[[ "$TRIGGER_COUNT" == 0 ]] || die "$DB.$TBL has $TRIGGER_COUNT trigger(s); remove/review before running"

# 5) Build dynamic SQL fragments for the 1..N-column PK
Q_TABLE="\`$DB\`.\`$TBL\`"
Q_COL="\`$COL_ACTUAL\`"
PENDING="NOT ($Q_COL <=> $TARGET_SQL)"

PK_SELECT=""; PK_BATCH_SELECT=""; PK_ASC=""; PK_DESC=""; PK_SET=""; PK_INTO=""; PK_VAR_LIST=""; PK_OUT=""
for (( i = 0; i < PK_COUNT; i++ )); do
  qi="\`${PK_NAMES[$i]}\`"
  vi="@pk_$i"
  sep=$( (( i > 0 )) && printf ', ' || printf '' )
  PK_SELECT+="${sep}${qi}"
  PK_BATCH_SELECT+="${sep}batch.${qi}"
  PK_ASC+="${sep}${qi} ASC"
  PK_DESC+="${sep}batch.${qi} DESC"
  PK_SET+="${sep}${vi} = NULL"
  PK_INTO+="${sep}${vi}"
  PK_VAR_LIST+="${sep}${vi}"

  case "${PK_TYPES[$i]}" in
    tinyint|smallint|mediumint|int|bigint|year|decimal|numeric|date|datetime|timestamp|time)
      expr="CONCAT('V:', CAST($vi AS CHAR))" ;;
    bit)
      expr="CONCAT('V:', CAST($vi + 0 AS CHAR))" ;;
    *)
      expr="CONCAT('V:', HEX($vi))" ;;
  esac
  PK_OUT+=", IF(@pk_0 IS NULL, '-', $expr)"
done

lower_bound() {
  (( HAVE_CURSOR )) || { printf '1 = 1'; return; }
  local rhs="" lit i
  for (( i = 0; i < PK_COUNT; i++ )); do
    case "${PK_TYPES[$i]}" in
      tinyint|smallint|mediumint|int|bigint|year|decimal|numeric|bit)
        lit="${CUR_VALS[$i]}" ;;
      date|datetime|timestamp|time)
        lit="'${CUR_VALS[$i]}'" ;;
      binary|varbinary|tinyblob|blob|mediumblob|longblob)
        lit="X'${CUR_VALS[$i]}'" ;;
      *)
        lit="_${PK_CHARSETS[$i]} X'${CUR_VALS[$i]}'" ;;
    esac
    (( i > 0 )) && rhs+=", "
    rhs+="$lit"
  done
  printf '(%s) > (%s)' "$PK_SELECT" "$rhs"
}

say "Preflight OK: engine=$ENGINE pk=(${PK_NAMES[*]}) types=(${PK_TYPES[*]}) batch=$BATCH_SIZE"
HAVE_CURSOR=0

while :; do
  LB="$(lower_bound)"
  if ! RESULT="$(mysql_run <<SQL
$TX_START
SET $PK_SET, @batch_affected = 0;

SELECT $PK_BATCH_SELECT
INTO $PK_INTO
FROM (
  SELECT $PK_SELECT FROM $Q_TABLE
  WHERE $LB
  ORDER BY $PK_ASC
  LIMIT $BATCH_SIZE
) AS batch
ORDER BY $PK_DESC
LIMIT 1;

UPDATE $Q_TABLE
SET $Q_COL = $TARGET_SQL
WHERE @pk_0 IS NOT NULL
  AND $LB
  AND ($PK_SELECT) <= ($PK_VAR_LIST)
  AND $PENDING;

SET @batch_affected = ROW_COUNT();
$TX_COMMIT

SELECT IF(@pk_0 IS NULL, '__NO_ROWS__', 'OK'), CAST(@batch_affected AS CHAR)$PK_OUT;
SQL
)"; then
    die "batch $((BATCH_NO + 1)) failed; keep writes paused and rerun from the beginning"
  fi

  [[ -n "${RESULT:-}" && "$RESULT" != *$'\n'* ]] || die "unexpected output on batch $((BATCH_NO + 1))"
  IFS=$'\t' read -r -a ROW <<< "$RESULT"
  [[ "${ROW[0]:-}" != '__NO_ROWS__' ]] || break
  (( ${#ROW[@]} == PK_COUNT + 2 )) && [[ "${ROW[0]}" == 'OK' && "${ROW[1]}" =~ ^[0-9]+$ ]] ||
    die "malformed batch result: '$RESULT'"

  AFFECTED="${ROW[1]}"
  for (( i = 0; i < PK_COUNT; i++ )); do
    raw="${ROW[$((i + 2))]}"
    [[ "$raw" == V:* ]] || die "missing V: prefix on PK col $i"
    val="${raw#V:}"
    case "${PK_TYPES[$i]}" in
      tinyint|smallint|mediumint|int|bigint|year|bit) [[ "$val" =~ ^-?[0-9]+$ ]] || die "bad int PK: '$val'" ;;
      decimal|numeric) [[ "$val" =~ ^-?[0-9]+([.][0-9]+)?$ ]] || die "bad decimal PK: '$val'" ;;
      date|datetime|timestamp|time) [[ "$val" =~ ^-?[0-9]{1,4}(-[0-9]{2}){0,2}(\ [0-9]{2}:[0-9]{2}:[0-9]{2})?(\.[0-9]+)?$ || "$val" =~ ^-?[0-9]+:[0-9]{2}:[0-9]{2}(\.[0-9]+)?$ ]] || die "bad temporal PK: '$val'" ;;
      *) [[ "$val" =~ ^([0-9A-Fa-f]{2})*$ ]] || die "bad hex PK: '$val'" ;;
    esac
    CUR_VALS[$i]="$val"
  done

  HAVE_CURSOR=1
  BATCH_NO=$((BATCH_NO + 1))
  TOTAL_UPDATED=$((TOTAL_UPDATED + AFFECTED))
  say "batch $BATCH_NO: updated $AFFECTED row(s)"
  sleep "$SLEEP_SECONDS"
done

REMAINING="$(mysql_run <<SQL
SELECT COUNT(*) FROM $Q_TABLE WHERE $PENDING;
SQL
)" || die "final verification query failed"
[[ "$REMAINING" =~ ^[0-9]+$ && "$REMAINING" == 0 ]] || die "verification failed: ${REMAINING:-unknown} row(s) still differ"

say "VERIFIED: 0 rows remain; $BATCH_NO batch(es), $TOTAL_UPDATED row(s) changed"