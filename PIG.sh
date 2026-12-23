#!/usr/bin/env bash
set -euo pipefail

# ===== 配置 =====
export MYSQL_PWD='密码'
MYSQL=(mysql -h127.0.0.1 -uUSER --default-character-set=utf8mb4 --connect-timeout=30)
DB=mydb;  TABLE=mytable
COL=status
NEW_VALUE='archived'                  # 数值型请设 NEW_IS_NUM=1
NEW_IS_NUM=0
FILTER="created_at < '2020-01-01'"    # 留空则等价全表
BATCH=5000
MAX_LOOPS=1000000

# ===== 新值表达式：hex 编码，免疫 sql_mode / 字符集 / 转义 =====
if [ "$NEW_IS_NUM" = 1 ]; then
  NEW_EXPR=$NEW_VALUE
else
  HEX=$(printf '%s' "$NEW_VALUE" | od -An -tx1 | tr -d ' \n')
  NEW_EXPR="CONVERT(X'$HEX' USING utf8mb4)"
fi

# ===== 循环，直到某轮影响 0 行 =====
total=0
for ((i=1; i<=MAX_LOOPS; i++)); do
  n=$("${MYSQL[@]}" -N -B -e "
    SET SESSION sql_select_limit = DEFAULT;
    UPDATE \`$DB\`.\`$TABLE\` SET \`$COL\` = $NEW_EXPR
     WHERE ($FILTER) AND NOT (\`$COL\` <=> $NEW_EXPR)
     LIMIT $BATCH;
    SELECT ROW_COUNT();
  " | tail -1)
  total=$((total + n))
  printf '[%d] +%d => %d\n' "$i" "$n" "$total" >&2
  [ "$n" -eq 0 ] && break
  sleep 0.05
done
echo "DONE total=$total" >&2