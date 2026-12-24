# claude-mem-forget

[English](#english) | [繁體中文](#繁體中文)

---

## English

Delete [claude-mem](https://github.com/thedotmack/claude-mem) memories by **project** or by **date** — including observations, summaries, prompts, tool uses and their Chroma vectors.

claude-mem has no built-in command for removing a whole project's memories. Deleting rows straight from SQLite leaves Chroma vectors and auxiliary tables behind (and the worker may re-create them). This script goes through the worker's own DELETE API wherever one exists, and only uses SQL for the tables the API doesn't touch.

### Requirements

- macOS (uses BSD `date -j`)
- `bash`, `sqlite3`, `curl`
- claude-mem worker running (tested on claude-mem 15.x – 17.x)

### Usage

```bash
./delete_project.sh <project> [<project> ...]          # delete whole project(s)
./delete_project.sh --before 2026-10-01                # delete everything before this date (local time 00:00)
./delete_project.sh --before 2026-10-01 --project X    # only project X before this date (--project can repeat)
./delete_project.sh --subagents-only <project>         # only memories created by subagents; keep the main agent's
./delete_project.sh --subagents-only --session <ID>    # same, limited to one Claude Code session
```

Options:

| Option | Meaning |
|---|---|
| `--subagents-only` | Delete only subagents' observations and tool uses. Sessions, summaries and prompts are kept. Combines with projects and `--before` |
| `--session <ID>` | Limit `--subagents-only` to one session (the Claude Code session ID) |
| `--dry-run` | Show what would be deleted, delete nothing |
| `--backup` | Back up the whole DB to `~/.claude-mem/backups/` first (off by default) |

**Always run with `--dry-run` first.** The preview lists every project's row counts and flags names with no data (likely typos). The real run asks for `y/N` confirmation.

Project names are the ones claude-mem stores, which are not always the folder name (e.g. git worktrees appear as `repo/worktree`). List them with:

```bash
sqlite3 ~/.claude-mem/claude-mem.db "SELECT project, count(*) FROM observations GROUP BY project;"
```

Tip — find projects whose folder no longer exists:

```bash
sqlite3 -separator $'\t' ~/.claude-mem/claude-mem.db \
  "SELECT DISTINCT project, cwd FROM sdk_sessions WHERE cwd IS NOT NULL;" |
while IFS=$'\t' read -r p d; do [ -d "$d" ] || echo "$p  ($d)"; done
```

### How it works

1. Deletes each matching session through the worker's `DELETE /api/sessions/...`, which cascades to observations, summaries, prompts, tool uses, deliverables and Chroma vectors.
2. Deletes orphan observations / summaries / prompts (no session row) one by one through the API.
3. Cleans tables the API doesn't handle with SQL: orphan `tool_uses`, `pending_messages`, `advisor_calls`, dedup tables, `work_state_entries`, orphan `deliverables`.

With `--before`, a session that crosses the cutoff is kept **whole**, and a work-state list is deleted only if **all** its entries are before the cutoff.

With `--subagents-only`, observations are deleted one by one through the API and `tool_uses` with SQL (there is no API for them). It also works while the session is still active. Screenshots (`~/.claude-mem/media-v1`) can't be traced back to a subagent, so they stay until the whole session is deleted.

### Notes

- **No backup by default.** Each backup is a full copy of the DB (often 300 MB+), and running once per project piles them up fast. Pass `--backup` if you want one.
- Sessions stuck in `active` state are refused by the worker. Mark them completed first if they're truly dead.
- SQLite doesn't shrink after deletion. Reclaim space with:
  ```bash
  sqlite3 ~/.claude-mem/claude-mem.db "VACUUM;" "PRAGMA wal_checkpoint(TRUNCATE);"
  ```
- **Cloud sync (cmem.ai) is not supported.** Rows synced from other devices are refused by the API, and SQL-deleted rows won't propagate.
- Unofficial tool, not affiliated with claude-mem. Use at your own risk.

---

## 繁體中文

依**專案**或**日期**刪除 [claude-mem](https://github.com/thedotmack/claude-mem) 的記憶，連同 observations、摘要、prompts、tool uses 與 Chroma 向量一起清掉。

claude-mem 沒有內建「刪除整個專案記憶」的指令。直接用 SQL 刪資料庫會留下 Chroma 向量和附屬表（worker 也可能再寫回來）。這支腳本盡量透過 worker 本身的 DELETE API 刪除，只有 API 不處理的表才用 SQL。

### 需求

- macOS（使用 BSD 的 `date -j`）
- `bash`、`sqlite3`、`curl`
- claude-mem worker 正在執行（已在 claude-mem 15.x – 17.x 測試）

### 用法

```bash
./delete_project.sh <專案> [<專案> ...]                  # 刪除整個專案（可一次多個）
./delete_project.sh --before 2026-10-01                # 刪除此日期（本地時間 00:00）之前的所有資料
./delete_project.sh --before 2026-10-01 --project X    # 只刪專案 X 在此日期前的資料（--project 可重複）
./delete_project.sh --subagents-only <專案>             # 只刪 subagent 產生的記憶，保留主 agent 的
./delete_project.sh --subagents-only --session <ID>    # 同上，只限一個 Claude Code session
```

選項：

| 選項 | 說明 |
|---|---|
| `--subagents-only` | 只刪 subagent 的 observations 與 tool uses，session、摘要、prompts 都保留。可搭配專案與 `--before` |
| `--session <ID>` | 讓 `--subagents-only` 只作用在一個 session（Claude Code 的 session ID） |
| `--dry-run` | 只顯示會刪多少，不實際刪除 |
| `--backup` | 刪除前先備份整份 DB 到 `~/.claude-mem/backups/`（預設不備份） |

**請先用 `--dry-run` 跑一次。** 預覽會列出每個專案的資料量，名稱查不到資料（多半是打錯）會特別標示。實際執行時會要求輸入 `y/N` 確認。

專案名稱以 claude-mem 記錄的為準，不一定等於資料夾名稱（例如 git worktree 會記成 `repo/worktree`）。查詢方式：

```bash
sqlite3 ~/.claude-mem/claude-mem.db "SELECT project, count(*) FROM observations GROUP BY project;"
```

小技巧：找出資料夾已經不存在的專案：

```bash
sqlite3 -separator $'\t' ~/.claude-mem/claude-mem.db \
  "SELECT DISTINCT project, cwd FROM sdk_sessions WHERE cwd IS NOT NULL;" |
while IFS=$'\t' read -r p d; do [ -d "$d" ] || echo "$p  ($d)"; done
```

### 運作方式

1. 對每個符合條件的 session 呼叫 worker 的 `DELETE /api/sessions/...`，會連帶刪除 observations、摘要、prompts、tool uses、deliverables 與 Chroma 向量。
2. 沒有對應 session 的孤兒 observations／摘要／prompts，逐筆透過 API 刪除。
3. API 不處理的表用 SQL 清理：孤兒 `tool_uses`、`pending_messages`、`advisor_calls`、去重表、`work_state_entries`、孤兒 `deliverables`。

使用 `--before` 時，跨過截止日的 session 會**整個保留**；work state 清單只有在**所有項目**都早於截止日時才會刪除。

使用 `--subagents-only` 時，observations 逐筆透過 API 刪除，`tool_uses` 沒有對應的 API，用 SQL 刪除；session 還在 `active` 也能刪。截圖（`~/.claude-mem/media-v1`）無法對應回是哪個 subagent 產生的，要等整個 session 刪除時才會清掉。

### 注意事項

- **預設不備份。** 每次備份都是整份 DB 的複本（常常超過 300 MB），一個專案跑一次很快就會堆積。需要備份請加 `--backup`。
- 卡在 `active` 狀態的 session 會被 worker 拒絕刪除。確定已經沒在用的話，先改成 completed 再刪。
- SQLite 刪除資料後檔案不會自動縮小，要回收空間請執行：
  ```bash
  sqlite3 ~/.claude-mem/claude-mem.db "VACUUM;" "PRAGMA wal_checkpoint(TRUNCATE);"
  ```
- **不支援雲端同步（cmem.ai）。** 從其他裝置同步來的資料 API 會拒絕刪除，用 SQL 刪掉的資料也不會同步出去。
- 非官方工具，與 claude-mem 無關。使用風險自負。

## License

MIT
