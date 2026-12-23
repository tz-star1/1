#!/usr/bin/env bash
#
# update_column_worklist.sh
#
# Set one column to one value across an entire table, in bounded batches,
# for ANY primary key (1..N columns, any mix of CHAR / VARCHAR / INT) and ANY
# storage engine.
#
# WHY THIS SHAPE
#   A keyset cursor must rebuild each key as a SQL literal on the client and
#   compare it with the same semantics the server used to order by. With
#   arbitrary CHAR/VARCHAR keys that means reproducing character set,
#   collation, PAD SPACE behaviour and coercibility exactly -- and a mismatch
#   skips rows silently. This script never compares a key. It snapshots the
#   primary keys into a work table numbered 1..n, then walks that INTEGER
#   sequence. Coverage is arithmetic over integers, not string comparison.
#
# THE GUARANTEE
#   Every row that existed in the table when the snapshot was taken is updated
#   exactly once. Proof: each snapshot row gets a distinct seq; each batch
#   handles a seq window and then deletes that window; the run ends only when
#   the work table is empty. No key semantics are involved anywhere.
#
#   Rows INSERTED after the snapshot are not covered -- by construction, not by
#   accident. Pause writes for a full guarantee over a moving table, or rerun
#   (step 1 re-snapshots) to sweep up late arrivals.
#
# RESUME
#   Just run it again. The work table is the cursor and it is durable. A crash
#   between the UPDATE and the DELETE re-updates that one window, which is
#   harmless. No state file, no lock-file cursor, nothing to go stale.
#
set -Eeuo pipefail
(( BASH_VERSINFO[0] >= 4 )) || { printf 'FATAL: Bash 4.0+ required\n' >&2; exit 1; }

# ============================== EDIT THIS BLOCK ==============================
DEFAULTS_FILE="${DEFAULTS_FILE:-$HOME/.my.cnf}"
DB="${DB:-}"                      # schema
TBL="${TBL:-}"                    # table to update
COL="${COL:-}"                    # column to set
#
# TARGET_SQL is interpolated as raw SQL. Write a literal that MATCHES THE
# COLUMN'S TYPE, with no outer parentheses:
#     text column      TARGET_SQL="'done'"      (or _utf8mb4 X'646f6e65')
#     integer column   TARGET_SQL="42"
#     decimal column   TARGET_SQL="19.95"
#     null             TARGET_SQL="NULL"
# Quoting a number for a numeric column is the one trap here: it makes the
# verification compare via DOUBLE, which is inexact past 2^53.
TARGET_SQL="${TARGET_SQL:-}"
#
BATCH="${BATCH:-1000}"            # seq values per batch
PAUSE="${PAUSE:-0.2}"             # seconds between batches
WORK_TBL="${WORK_TBL:-}"          # default: <TBL>__worklist, same schema
WORK_ENGINE="${WORK_ENGINE:-InnoDB}"
VERIFY="${VERIFY:-1}"             # 1 => final COUNT(*) sanity check
# =============================================================================

say() { printf '[%s] %s\n' "$(date '+%F %T')" "$*" >&2; }
die() { say "FATAL: $*"; exit 1; }
ident_ok() { [[ "$1" =~ ^[A-Za-z_][A-Za-z0-9_\$]*$ ]]; }

[[ -n "$DB"  ]] || die "DB must be set"
[[ -n "$TBL" ]] || die "TBL must be set"
[[ -n "$COL" ]] || die "COL must be set"
[[ -n "$TARGET_SQL" ]] || die "TARGET_SQL must be set (use \"NULL\" for SQL NULL)"
[[ -n "$WORK_TBL" ]] || WORK_TBL="${TBL}__worklist"
for v in DB TBL COL WORK_TBL WORK_ENGINE; do
  ident_ok "${!v}" || die "unsafe SQL identifier in $v: '${!v}'"
done
[[ "$BATCH" =~ ^[1-9][0-9]*$ ]] || die "BATCH must be a positive integer"
[[ "$PAUSE" =~ ^[0-9]+([.][0-9]+)?$ ]] || die "PAUSE must be a non-negative number"
[[ -r "$DEFAULTS_FILE" ]] || die "cannot read $DEFAULTS_FILE"
command -v mysql >/dev/null 2>&1 || die "mysql client not in PATH"

# One run per table. Two concurrent runs would drain the same work table and
# each could delete a window the other had not yet updated.
if command -v flock >/dev/null 2>&1; then
  LOCK="${TMPDIR:-/tmp}/update_column_worklist.${DB}.${TBL}.$(id -u 2>/dev/null || echo 0).lock"
  exec 9>"$LOCK" || die "cannot open lock file: $LOCK"
  flock -n 9 || die "another run holds $LOCK"
else
  die "flock(1) not found; concurrent runs cannot be prevented. Install util-linux, or confirm no other run is active and delete this check."
fi

# sql_select_limit / sql_big_selects / sql_safe_updates neutralise a
# 'safe-updates' or 'select-limit' line in the defaults file, which would
# otherwise truncate a lookup or abort a scan mid-window.
mysql_run() {
  { cat <<'PRE'
SET SESSION sql_select_limit = DEFAULT;
SET SESSION sql_big_selects = 1;
SET SESSION sql_safe_updates = 0;
SET SESSION sql_mode = IF(
  FIND_IN_SET('STRICT_ALL_TABLES', @@SESSION.sql_mode),
  @@SESSION.sql_mode,
  CONCAT_WS(',', NULLIF(@@SESSION.sql_mode, ''), 'STRICT_ALL_TABLES')
);
PRE
    cat
  } | mysql --defaults-file="$DEFAULTS_FILE" --default-character-set=utf8mb4 \
            --batch --skip-column-names --skip-force "$DB"
}

DB_L="'$DB'"; TBL_L="'$TBL'"; WRK_L="'$WORK_TBL'"
Q_TBL="\`$DB\`.\`$TBL\`"; Q_WRK="\`$DB\`.\`$WORK_TBL\`"; Q_COL="\`$COL\`"

# ----------------------------- preflight -------------------------------------
say "Preflight: $DB.$TBL"

META="$(mysql_run <<SQL
SELECT COALESCE(TABLE_TYPE,''), COALESCE(ENGINE,'')
FROM information_schema.TABLES
WHERE TABLE_SCHEMA = $DB_L AND TABLE_NAME = $TBL_L;
SQL
)" || die "cannot connect or read table metadata"
[[ -n "$META" && "$META" != *$'\n'* ]] || die "$DB.$TBL not found"
IFS=$'\t' read -r TTYPE ENGINE <<< "$META"
[[ "$TTYPE" == 'BASE TABLE' ]] || die "$DB.$TBL is '$TTYPE', not a BASE TABLE"
say "engine: ${ENGINE:-unknown} (any engine is fine)"

# Primary-key columns, in index order. A prefix key part (e.g. name(20)) is
# fine here: the prefix is unique, so the full column is too, and we join on
# the full column.
PK_COLS="$(mysql_run <<SQL
SELECT COLUMN_NAME FROM information_schema.STATISTICS
WHERE TABLE_SCHEMA = $DB_L AND TABLE_NAME = $TBL_L AND INDEX_NAME = 'PRIMARY'
ORDER BY SEQ_IN_INDEX;
SQL
)" || die "cannot read primary-key metadata"
[[ -n "$PK_COLS" ]] || die "$DB.$TBL has no PRIMARY KEY; this template needs one to identify a row"

mapfile -t PK < <(printf '%s\n' "$PK_COLS")
(( ${#PK[@]} >= 1 )) || die "no primary-key columns returned"
for c in "${PK[@]}"; do
  ident_ok "$c" || die "primary-key column '$c' is not a simple ASCII identifier; quote it by hand"
  [[ "${c,,}" != "${COL,,}" ]] || die "target column '$COL' is part of the primary key"
done
say "primary key: ${#PK[@]} column(s) -- ${PK[*]}"

COL_META="$(mysql_run <<SQL
SELECT COUNT(*), COALESCE(MAX(IF(GENERATION_EXPRESSION IS NULL OR GENERATION_EXPRESSION='', 0, 1)), 0)
FROM information_schema.COLUMNS
WHERE TABLE_SCHEMA = $DB_L AND TABLE_NAME = $TBL_L AND LOWER(COLUMN_NAME) = LOWER($(printf "'%s'" "$COL"));
SQL
)" || die "cannot read column metadata"
IFS=$'\t' read -r COL_N COL_GEN <<< "$COL_META"
[[ "$COL_N" == 1 ]] || die "target column '$COL' does not exist"
[[ "$COL_GEN" == 0 ]] || die "'$COL' is a generated column and cannot be updated directly"

TRIGS="$(mysql_run <<SQL
SELECT COUNT(*) FROM information_schema.TRIGGERS
WHERE EVENT_OBJECT_SCHEMA = $DB_L AND EVENT_OBJECT_TABLE = $TBL_L;
SQL
)" || die "cannot inspect triggers"
[[ "$TRIGS" =~ ^[0-9]+$ ]] || die "unexpected trigger count '$TRIGS'"
(( TRIGS == 0 )) || say "WARNING: $TRIGS trigger(s) on this table. Coverage is still guaranteed, but a trigger may overwrite $COL or touch other rows."

# Build the join clause and column lists once. Equality on identically typed
# columns -- no literals, so no character set or collation question arises.
JOIN=""; CSV=""
for c in "${PK[@]}"; do
  [[ -z "$JOIN" ]] || JOIN+=" AND "
  JOIN+="t.\`$c\` = w.\`$c\`"
  [[ -z "$CSV" ]] || CSV+=", "
  CSV+="\`$c\`"
done

# --------------------------- snapshot / resume -------------------------------
WRK_EXISTS="$(mysql_run <<SQL
SELECT COUNT(*) FROM information_schema.TABLES
WHERE TABLE_SCHEMA = $DB_L AND TABLE_NAME = $WRK_L;
SQL
)" || die "cannot check for $WORK_TBL"
[[ "$WRK_EXISTS" =~ ^[0-9]+$ ]] || die "unexpected result checking $WORK_TBL"

if (( WRK_EXISTS )); then
  HAVE="$(mysql_run <<SQL
SELECT GROUP_CONCAT(LOWER(COLUMN_NAME) ORDER BY ORDINAL_POSITION SEPARATOR ',')
FROM information_schema.COLUMNS
WHERE TABLE_SCHEMA = $DB_L AND TABLE_NAME = $WRK_L;
SQL
)" || die "cannot read $WORK_TBL metadata"
  WANT="seq"; for c in "${PK[@]}"; do WANT+=",${c,,}"; done
  [[ "$HAVE" == "$WANT" ]] ||
    die "$DB.$WORK_TBL exists with columns '$HAVE' but this job needs '$WANT'. Drop it to start fresh."
  LEFT="$(mysql_run <<< "SELECT COUNT(*) FROM $Q_WRK;")" || die "cannot count $WORK_TBL"
  say "resuming: $LEFT key(s) left in $WORK_TBL"
else
  say "snapshotting primary keys into $DB.$WORK_TBL"
  # Explicit column definitions come first, then the SELECT's columns; the
  # AUTO_INCREMENT fills 1..n. On MySQL 5.7 with enforce_gtid_consistency=ON,
  # CREATE TABLE ... SELECT is rejected -- create the table by hand there and
  # INSERT ... SELECT into it, then rerun.
  mysql_run <<SQL || die "cannot create $WORK_TBL"
CREATE TABLE $Q_WRK (
  seq BIGINT NOT NULL AUTO_INCREMENT PRIMARY KEY
) ENGINE=$WORK_ENGINE AS SELECT $CSV FROM $Q_TBL;
SQL
  LEFT="$(mysql_run <<< "SELECT COUNT(*) FROM $Q_WRK;")" || die "cannot count $WORK_TBL"
  say "snapshot: $LEFT key(s)"
fi
[[ "$LEFT" =~ ^[0-9]+$ ]] || die "unexpected work-table count '$LEFT'"

# ------------------------------- drain ---------------------------------------
BATCH_NO=0; TOTAL=0
trap 'say "interrupted after $BATCH_NO batch(es), $TOTAL row(s) changed; rerun to resume from $WORK_TBL"; exit 130' INT TERM

say "Draining in windows of $BATCH (pause ${PAUSE}s)"
while :; do
  LO="$(mysql_run <<< "SELECT COALESCE(MIN(seq), -1) FROM $Q_WRK;")" ||
    die "cannot read next window; nothing was deleted, rerun to resume"
  [[ "$LO" =~ ^-?[0-9]+$ ]] || die "unexpected MIN(seq) '$LO'"
  (( LO >= 0 )) || break
  HI=$(( LO + BATCH - 1 ))

  # The UPDATE carries NO 'already correct' predicate on purpose. Such a
  # predicate would compare $COL with TARGET_SQL, reintroducing exactly the
  # type- and collation-sensitive comparison this design removes; a mismatch
  # there would skip rows. Writing a value a row already holds costs nothing:
  # the engine reports it as unchanged and does not rewrite the page.
  AFF="$(mysql_run <<SQL
START TRANSACTION;
UPDATE $Q_TBL AS t JOIN $Q_WRK AS w ON $JOIN
SET t.$Q_COL = $TARGET_SQL
WHERE w.seq BETWEEN $LO AND $HI;
SET @n = ROW_COUNT();
DELETE FROM $Q_WRK WHERE seq BETWEEN $LO AND $HI;
COMMIT;
SELECT CAST(@n AS CHAR);
SQL
)" || die "batch $((BATCH_NO+1)) [seq $LO..$HI] failed; that window is still in $WORK_TBL, rerun to resume"
  [[ "$AFF" =~ ^[0-9]+$ ]] || die "unexpected ROW_COUNT '$AFF'"

  BATCH_NO=$((BATCH_NO+1)); TOTAL=$((TOTAL+AFF))
  say "batch $BATCH_NO: seq $LO..$HI, $AFF row(s) changed (running total $TOTAL)"
  sleep "$PAUSE"
done

REMAIN="$(mysql_run <<< "SELECT COUNT(*) FROM $Q_WRK;")" || die "cannot confirm $WORK_TBL is empty"
[[ "$REMAIN" == 0 ]] || die "$WORK_TBL still holds $REMAIN key(s); the sweep did not finish"

say "COVERED: every key in the snapshot was updated and removed from the work list"
say "Completed: $BATCH_NO batch(es), $TOTAL row(s) changed"

# Advisory only. Unlike the coverage proof above, this compares values, so it
# depends on TARGET_SQL matching the column's type. A non-zero count means
# either rows arrived after the snapshot, or a trigger rewrote $COL, or
# TARGET_SQL is typed wrongly -- not that a snapshot row was missed.
if [[ "$VERIFY" == 1 ]]; then
  PEND="$(mysql_run <<< "SELECT COUNT(*) FROM $Q_TBL WHERE NOT ($Q_COL <=> $TARGET_SQL);")" ||
    die "verification query failed"
  [[ "$PEND" =~ ^[0-9]+$ ]] || die "unexpected verification result '$PEND'"
  if [[ "$PEND" == 0 ]]; then
    say "VERIFIED: 0 row(s) differ from the target value"
  else
    say "NOTE: $PEND row(s) differ from the target value (inserted after the snapshot, trigger, or TARGET_SQL type mismatch). Rerun to re-snapshot and sweep these."
  fi
fi

say "Done. Drop the work list when satisfied:  DROP TABLE $Q_WRK;"
