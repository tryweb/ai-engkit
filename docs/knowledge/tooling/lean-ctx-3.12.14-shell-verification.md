# lean-ctx 3.12.14 ctx_shell 功能＋壓力驗證（dev）

## Context

`Dockerfile` 已將 `ARG LEANCTX_VERSION` 推到 `3.12.14`，`ai-engkit-v2dev`
容器回報同版本。本條目記錄 2026-12-07 在 dev 容器內對 `ctx_shell`
（含 CLI `lean-ctx -c` 路徑與 MCP 路徑）的功能驗證與壓力測試結果，
以及一個 CLI/MCP 路徑差異。

## Problem

3.12.14 含兩個與 shell 路徑直接相關的修復（#2300 mcp stderr hang、
#2305 agent shell 重啟 `compress`），需在 dev 確認修復生效且無退化；
同時 v2 知識庫對 `ctx_shell` 的契約（bash-c 封鎖、背景無通知、cwd 單
call、triage off）需在新版本下重驗。

## Solution

功能驗證全過；壓力測試五項全過（併發、大輸出、連發、stderr 洪水、
MCP 併發）。唯一差異點：CLI `lean-ctx -c "bash /tmp/script.sh"` 會被
擋（nested shell），因 `-c` 本體已在 shell 內執行；MCP `ctx_shell`
路徑的 script-file 模式不受影響（官方 BLOCKED 訊息原文即推薦此寫法）。
CLI 下改為直接貼上檔案內容當命令。

## Why It Works

- #2300：stderr 改走 bounded buffer（256KiB），不讀者丟最舊行，server
  永不阻塞——5000 行 stderr 洪水實測全量吐出、正常結束。
- #2305：`compress`／`compress diff` 改列為 view——實測 `--help` 與
  pipeline preview 皆可跑。
- 大輸出走既有取樣＋tee 歸檔（`seq 1 20000`：59.0k → 54 tok，0.3s）；
  背景任務 launch→poll→completed 契約不變；`cd` 僅當 call 有效。

## Side Effects / Tradeoffs

- S3 連發 0.24s/個為 `docker exec`＋行程啟動固定開銷，非 lean-ctx 瓶頸
  （MCP 5 併發僅 161ms 佐證）。
- 未測極限：上百併發、GB 級輸出、`timeout_ms` 上限（1h）邊界；以目前
  agent 用量（單次呼叫、數百行內）餘裕充足。
- 本體會話容器當時仍為 3.12.13（重建後跟上）；MCP 背景測試在 3.12.13
  路徑執行，機制與 3.12.14 相同。

## Evidence

- Tests（dev 容器，`lean-ctx --version` = 3.12.14，`doctor 46/46`）：
  - T1–T5：echo 直出、exit 3 透出、`seq 1 200` 取樣＋歸檔、`bash -c` 被擋。
  - T7/T10：`lean-ctx compress --help`、`compress diff -` 正常。
  - T8：`lean-ctx read <專案內檔> -m full` 全文直出（`/etc` 外檔被 path
    jail 擋為預期行為）。
  - S1：10 個 `sleep 2` 併發全回；S2：`seq 1 20000` 0.3s；S3：20 連發
    4.8s 全過；S4：5000 行 stderr 無 hang；S5：MCP 5 併發 161ms 全回。
- Diagnostics：`lean-ctx doctor`——triage off、redaction on、daemon
  running、allowlist 241 條（`docker compose` 精確匹配／遮蔽兩則既有警告）。
- Logs / observed behavior：CLI `-c "bash /tmp/run314.sh"` →
  `[BLOCKED — DO NOT RETRY] A nested 'bash' is not run`（exit 126）；
  直接貼內容 `lean-ctx -c "echo ...; echo ..."` 正常。
- Docs / source references：
  [v3.12.14 release notes](https://github.com/yvgude/lean-ctx/releases/tag/v3.12.14)
  （#2300、#2302、#2303、#2304、#2305）。

## Related Files

- `Dockerfile`（`ARG LEANCTX_VERSION=3.12.14`）
- `docker-compose.v2.dev.yml`（dev 容器定義）
- `docs/knowledge/tooling/lean-ctx-bash-c-permanent-block.md`（bash-c 封鎖）
- `docs/knowledge/tooling/lean-ctx-shell-background-no-notification.md`（背景 poll 制）
- `docs/knowledge/tooling/lean-ctx-shell-cwd-call-scoped.md`（cwd 單 call）
- `docs/knowledge/tooling/v2-leanctx-explicit-call.md`（v2 顯式呼叫契約）

## Tags

- lean-ctx
- lean-ctx-3.12.14
- ctx-shell
- stress-test
- verification
