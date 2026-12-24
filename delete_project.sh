#!/bin/bash
# 刪除 claude-mem 記憶（適用 claude-mem 15.x–17.x）
#
# 用法:
#   ./delete_project.sh <project> [<project> ...]          刪除整個專案（可一次指定多個）
#   ./delete_project.sh --before 2026-10-01                刪除所有專案在此日期（本地時間 00:00）之前的資料
#   ./delete_project.sh --before 2026-10-01 --project X    只刪專案 X 在此日期之前的資料（--project 可重複）
#   ./delete_project.sh --subagents-only <project>         只刪 subagent 產生的 observations 與 tool_uses，保留主 agent 的
#   ./delete_project.sh --subagents-only --session <ID>    同上，只限一個 session（ID 是 Claude Code 的 session ID；可再搭配專案、--before）
#   加上 --dry-run 只顯示會刪幾筆，不實際刪除
#   加上 --backup  刪除前先備份 DB 到 ~/.claude-mem/backups/（預設不備份）
#
# 做法:
#   1. 以 session 為單位呼叫 worker 的 DELETE /api/sessions/... —— 它會一併刪掉
#      observations / summaries / prompts / tool_uses，並清掉 Chroma 向量
#   2. 沒有對應 session 的孤兒 observation / summary / prompt，逐筆呼叫 DELETE API
#   3. 用 SQL 清掉 API 不會處理的附屬表（pending_messages、advisor_calls、去重表…）
#   --subagents-only 不刪 session：observations 逐筆呼叫 DELETE API，tool_uses 沒有 API，用 SQL 刪。
#   摘要、prompts 沒有記錄來自哪個 agent，一律保留；截圖（media）也對不回 subagent，不會處理。
# 預設不備份（要備份加 --backup）。需要 worker 正在執行。
#
# 給日後修改這支腳本的人／agent：「預設不備份」是刻意的設計——
# 每次備份都是整份 DB（常超過 300 MB），逐專案執行會快速累積（曾堆到 3.6 GB）。
# 請勿改回預設備份，也不要加自動備份；需要備份的人自己加 --backup。

set -euo pipefail

DB="$HOME/.claude-mem/claude-mem.db"
BACKUP_DIR="$HOME/.claude-mem/backups"
PORT=$(sed -n 's/.*"CLAUDE_MEM_WORKER_PORT": *"\([0-9]*\)".*/\1/p' "$HOME/.claude-mem/settings.json" 2>/dev/null)
API="http://127.0.0.1:${PORT:-37777}"

usage() {
  sed -n '/^# 用法:/,/^#$/p' "$0" | sed 's/^# \{0,1\}//'
  exit 1
}

PROJECTS=()
BEFORE=""
DRY_RUN=0
SUBAGENTS_ONLY=0
SESSION=""  # 只搭配 --subagents-only
BACKUP=""   # 有加 --backup 才會設定路徑
while [ $# -gt 0 ]; do
  case "$1" in
    --before)  BEFORE="${2:-}"; shift 2 ;;
    --project) [ -n "${2:-}" ] || usage; PROJECTS+=("$2"); shift 2 ;;
    --subagents-only) SUBAGENTS_ONLY=1; shift ;;
    --session) [ -n "${2:-}" ] || usage; SESSION="$2"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --backup)  BACKUP="$BACKUP_DIR/claude-mem-before-delete-$(date +%Y%m%d-%H%M%S).db"; shift ;;
    -h|--help) usage ;;
    -*)        echo "未知參數: $1"; usage ;;
    *)         PROJECTS+=("$1"); shift ;;
  esac
done
[ ${#PROJECTS[@]} -eq 0 ] && [ -z "$BEFORE" ] && [ -z "$SESSION" ] && usage
if [ -n "$SESSION" ] && [ "$SUBAGENTS_ONLY" = 0 ]; then
  echo "--session 只能搭配 --subagents-only 使用"; exit 1
fi

q() { sqlite3 -cmd ".timeout 10000" "$DB" "$@"; }
# 轉成 SQL 字串常值（單引號加倍）；跳脫要在雙引號外做，否則反斜線會留下來
sqlstr() { local s=${1//\'/\'\'}; printf "'%s'" "$s"; }

# ---- 組出篩選條件 ----
PROJ_IN=""   # SQL IN 清單，例如 'a','b'
for p in ${PROJECTS[@]+"${PROJECTS[@]}"}; do
  PROJ_IN="${PROJ_IN:+$PROJ_IN,}$(sqlstr "$p")"
done
PROJ_COND=""   # sdk_sessions s 的專案條件，刪除與「保留 session」統計共用
[ -n "$PROJ_IN" ] && PROJ_COND="AND s.project IN ($PROJ_IN)"
SES_WHERE="content_session_id IS NOT NULL $PROJ_COND"
ROW_FILTER="1=1"   # 給 observations / session_summaries / user_prompts 等有 created_at_epoch 的表
if [ -n "$BEFORE" ]; then
  if ! SECS=$(date -j -f "%Y-%m-%d %H:%M:%S" "$BEFORE 00:00:00" +%s 2>/dev/null); then
    echo "日期格式錯誤，請用 YYYY-MM-DD: $BEFORE"; exit 1
  fi
  CUTOFF="${SECS}000"
  ROW_FILTER="created_at_epoch < $CUTOFF"
  # 只刪「完全在截止日前」的 session；跨過截止日的 session 整個保留
  SES_WHERE="$SES_WHERE AND s.started_at_epoch < $CUTOFF
    AND NOT EXISTS (SELECT 1 FROM observations x WHERE x.memory_session_id = s.memory_session_id AND x.created_at_epoch >= $CUTOFF)
    AND NOT EXISTS (SELECT 1 FROM session_summaries x WHERE x.memory_session_id = s.memory_session_id AND x.created_at_epoch >= $CUTOFF)
    AND NOT EXISTS (SELECT 1 FROM user_prompts x WHERE x.session_db_id = s.id AND x.created_at_epoch >= $CUTOFF)"
fi
OBS_FILTER="$ROW_FILTER"
PROMPT_FILTER="$ROW_FILTER"
if [ -n "$PROJ_IN" ]; then
  OBS_FILTER="$OBS_FILTER AND project IN ($PROJ_IN)"
  # user_prompts 沒有 project 欄位，孤兒 prompt 無法判斷專案，只在「不指定專案」時處理
  PROMPT_FILTER="0"
fi

# ---- 兩種模式共用的步驟 ----
# dry-run 到此為止；否則檢查 worker、要求確認、視需要備份
confirm_or_exit() {
  if [ "$DRY_RUN" = 1 ]; then
    echo "(dry-run，未刪除任何資料)"
    exit 0
  fi

  if ! curl -sf -m 5 "$API/api/health" >/dev/null; then
    echo "連不到 claude-mem worker ($API)，請先確認 worker 正在執行"; exit 1
  fi

  read -r -p "確認刪除？ (y/N) " CONFIRM
  if [ "$CONFIRM" != "y" ] && [ "$CONFIRM" != "Y" ]; then
    echo "已取消"
    exit 0
  fi

  # ---- 備份（只有加 --backup 才做）----
  if [ -n "$BACKUP" ]; then
    mkdir -p "$BACKUP_DIR"
    q ".backup '$BACKUP'"
    echo "已備份到 $BACKUP"
  fi
}

FAILED=0
RESP=$(mktemp)
trap 'rm -f "$RESP"' EXIT
call_delete() {
  local path="$1" code
  code=$(curl -s -o "$RESP" -w '%{http_code}' -m 30 -X DELETE "$API$path") || code="000"
  if [ "$code" != "200" ]; then
    echo "  失敗 [$code] $path: $(cat "$RESP" 2>/dev/null)"
    FAILED=$((FAILED + 1))
  fi
}

finish() {
  echo
  [ -n "$BACKUP" ] && echo "備份: $BACKUP"
  if [ "$FAILED" -gt 0 ]; then
    echo "完成，但有 $FAILED 筆 API 刪除失敗（見上方訊息）"
    exit 1
  fi
  echo "完成！剩餘: observations $(q "SELECT count(*) FROM observations") 筆、sessions $(q "SELECT count(*) FROM sdk_sessions") 個"
}

# ---- 只刪 subagent 的模式 ----
if [ "$SUBAGENTS_ONLY" = 1 ]; then
  SUB_OBS="$OBS_FILTER AND agent_id IS NOT NULL"
  SUB_TOOL="$SUB_OBS"
  MAIN_OBS="$OBS_FILTER AND agent_id IS NULL"
  if [ -n "$SESSION" ]; then
    SES_SQL="content_session_id = $(sqlstr "$SESSION")"
    if [ "$(q "SELECT count(*) FROM sdk_sessions WHERE $SES_SQL")" = 0 ]; then
      echo "找不到 session: $SESSION"; exit 1
    fi
    IN_SESSION="memory_session_id IN (SELECT memory_session_id FROM sdk_sessions WHERE $SES_SQL)"
    SUB_OBS="$SUB_OBS AND $IN_SESSION"
    MAIN_OBS="$MAIN_OBS AND $IN_SESSION"
    SUB_TOOL="$SUB_TOOL AND $SES_SQL"
  fi
  echo "條件: 只刪 subagent ${PROJ_IN:+專案 = $PROJ_IN }${SESSION:+session = $SESSION }${BEFORE:+日期 < ${BEFORE}（本地時間）}"
  echo "將刪除 subagent 的"
  echo "  observations:      $(q "SELECT count(*) FROM observations WHERE $SUB_OBS") 筆"
  q -separator ' ' "SELECT '    - ' || project || ' / ' || COALESCE(agent_type, '?') || ':', count(*) FROM observations WHERE $SUB_OBS GROUP BY project, agent_type ORDER BY count(*) DESC"
  echo "  tool_uses:         $(q "SELECT count(*) FROM tool_uses WHERE $SUB_TOOL") 筆"
  echo "保留同範圍內主 agent 的 observations: $(q "SELECT count(*) FROM observations WHERE $MAIN_OBS") 筆（session、摘要、prompts 也都保留）"
  echo
  confirm_or_exit

  echo "刪除 subagent 的 observations..."
  N=0
  while read -r id; do
    call_delete "/api/observation/$id"
    N=$((N + 1))
    if [ $((N % 500)) -eq 0 ]; then echo "  已處理 $N 筆"; fi
  done < <(q "SELECT id FROM observations WHERE $SUB_OBS")
  echo "刪除 subagent 的 tool_uses..."
  q "DELETE FROM tool_uses WHERE $SUB_TOOL;"
  finish
  exit 0
fi

# 注意 NULL：`NULL NOT IN (...)` 永遠不成立，要另外判斷
NO_SESSION_OBS="(memory_session_id IS NULL OR memory_session_id NOT IN (SELECT memory_session_id FROM sdk_sessions WHERE memory_session_id IS NOT NULL))"
NO_SESSION_PROMPT="(session_db_id IS NULL OR session_db_id NOT IN (SELECT id FROM sdk_sessions))"
ORPHAN_OBS_SQL="SELECT id FROM observations WHERE $OBS_FILTER AND $NO_SESSION_OBS"
ORPHAN_SUM_SQL="SELECT id FROM session_summaries WHERE $OBS_FILTER AND $NO_SESSION_OBS"
ORPHAN_PROMPT_SQL="SELECT id FROM user_prompts WHERE $PROMPT_FILTER AND $NO_SESSION_PROMPT"
SES_IDS="SELECT s.id FROM sdk_sessions s WHERE $SES_WHERE"
SES_MSIDS="SELECT s.memory_session_id FROM sdk_sessions s WHERE $SES_WHERE"
ORPHAN_TOOL_SQL="SELECT id FROM tool_uses WHERE $OBS_FILTER AND (session_db_id IS NULL OR session_db_id NOT IN (SELECT id FROM sdk_sessions))"
# deliverables：session 存在時由 API 連同 session 一起刪；這裡只處理找不到 session 的
NO_SESSION_DELIV="NOT EXISTS (SELECT 1 FROM sdk_sessions s WHERE s.content_session_id = d.content_session_id AND s.platform_source = COALESCE(d.platform_source, 'claude'))"
ORPHAN_DELIV_SQL="SELECT d.id FROM deliverables d WHERE $OBS_FILTER AND $NO_SESSION_DELIV"
# work_state 是「最新值為準」的累加紀錄，只能整份清單一起刪：
# 指定日期時，只刪「所有項目都在截止日前」的清單，不拆散跨過截止日的清單
WS_WHERE="1=1"
[ -n "$PROJ_IN" ] && WS_WHERE="project IN ($PROJ_IN)"
WS_LISTS_SQL="SELECT project, list_name FROM work_state_entries WHERE $WS_WHERE
  GROUP BY project, list_name ${BEFORE:+HAVING max(created_at_epoch) < $CUTOFF}"

# ---- 預覽 ----
echo "條件: ${PROJ_IN:+專案 = $PROJ_IN }${BEFORE:+日期 < ${BEFORE}（本地時間）}"
# 逐一列出各專案的資料量；0 筆通常代表名稱打錯
for p in ${PROJECTS[@]+"${PROJECTS[@]}"}; do
  pe=$(sqlstr "$p")
  n_obs=$(q "SELECT count(*) FROM observations WHERE project = $pe")
  n_ses=$(q "SELECT count(*) FROM sdk_sessions WHERE project = $pe")
  if [ "$n_obs" = 0 ] && [ "$n_ses" = 0 ]; then
    echo "  $p: 找不到任何資料（名稱打錯？）"
  else
    echo "  $p: sessions $n_ses 個、observations $n_obs 筆（不分日期）"
  fi
done
echo
echo "將刪除 sessions: $(q "SELECT count(*) FROM sdk_sessions s WHERE $SES_WHERE") 個，連同其中的"
echo "  observations:      $(q "SELECT count(*) FROM observations WHERE memory_session_id IN ($SES_MSIDS)") 筆"
echo "  session_summaries: $(q "SELECT count(*) FROM session_summaries WHERE memory_session_id IN ($SES_MSIDS)") 筆"
echo "  user_prompts:      $(q "SELECT count(*) FROM user_prompts WHERE session_db_id IN ($SES_IDS)") 筆"
echo "  tool_uses:         $(q "SELECT count(*) FROM tool_uses WHERE session_db_id IN ($SES_IDS)") 筆"
echo "  pending_messages:  $(q "SELECT count(*) FROM pending_messages WHERE session_db_id IN ($SES_IDS)") 筆"
echo "另外沒有對應 session 的孤兒資料:"
echo "  observations:      $(q "SELECT count(*) FROM ($ORPHAN_OBS_SQL)") 筆"
echo "  session_summaries: $(q "SELECT count(*) FROM ($ORPHAN_SUM_SQL)") 筆"
echo "  user_prompts:      $(q "SELECT count(*) FROM ($ORPHAN_PROMPT_SQL)") 筆"
echo "  tool_uses:         $(q "SELECT count(*) FROM ($ORPHAN_TOOL_SQL)") 筆"
echo "其他附帶資料:"
echo "  deliverables:      $(q "SELECT count(*) FROM deliverables d WHERE d.content_session_id IN (SELECT s.content_session_id FROM sdk_sessions s WHERE $SES_WHERE) OR d.id IN ($ORPHAN_DELIV_SQL)") 筆"
echo "  work_state 清單:   $(q "SELECT count(*) FROM ($WS_LISTS_SQL)") 份（$(q "SELECT count(*) FROM work_state_entries WHERE (project, list_name) IN ($WS_LISTS_SQL)") 筆紀錄）"
if [ -n "$BEFORE" ]; then
  KEPT=$(q "SELECT count(*) FROM sdk_sessions s WHERE s.started_at_epoch < $CUTOFF $PROJ_COND AND s.id NOT IN ($SES_IDS)")
  [ "$KEPT" != "0" ] && echo "注意: 有 $KEPT 個 session 開始於截止日前、但持續到截止日後，會整個保留"
fi
echo

confirm_or_exit

# ---- 1. 以 session 為單位刪除 ----
echo "刪除 sessions..."
while IFS=$'\t' read -r platform csid; do
  call_delete "/api/sessions/$platform/$csid"
done < <(q -separator $'\t' "SELECT COALESCE(s.platform_source, 'claude'), s.content_session_id FROM sdk_sessions s WHERE $SES_WHERE")

# ---- 2. 孤兒資料逐筆刪除 ----
echo "刪除孤兒資料..."
for kind in observation summary prompt; do
  case "$kind" in
    observation) sql="$ORPHAN_OBS_SQL" ;;
    summary)     sql="$ORPHAN_SUM_SQL" ;;
    prompt)      sql="$ORPHAN_PROMPT_SQL" ;;
  esac
  while read -r id; do
    call_delete "/api/$kind/$id"
  done < <(q "$sql")
done

# ---- 3. 清掉 API 不處理的附屬表 ----
EXTRA_PROJECT_SQL=""
[ -n "$PROJ_IN" ] && [ -z "$BEFORE" ] && EXTRA_PROJECT_SQL="
DELETE FROM token_df   WHERE project IN ($PROJ_IN);
DELETE FROM dedup_meta WHERE project IN ($PROJ_IN);"
q "
PRAGMA foreign_keys = ON;
BEGIN;
DELETE FROM pending_messages WHERE session_db_id NOT IN (SELECT id FROM sdk_sessions);
DELETE FROM advisor_calls    WHERE session_db_id NOT IN (SELECT id FROM sdk_sessions);
DELETE FROM tool_uses        WHERE id IN ($ORPHAN_TOOL_SQL);
DELETE FROM observation_files WHERE observation_id NOT IN (SELECT id FROM observations);
DELETE FROM observation_dedup_candidates
  WHERE observation_id NOT IN (SELECT id FROM observations)
     OR duplicate_of_id NOT IN (SELECT id FROM observations);
DELETE FROM work_state_entries WHERE (project, list_name) IN ($WS_LISTS_SQL);
DELETE FROM deliverables       WHERE id IN ($ORPHAN_DELIV_SQL);
$EXTRA_PROJECT_SQL
COMMIT;"

finish
