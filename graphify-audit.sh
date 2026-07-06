#!/usr/bin/env bash
# graphify-audit.sh
# 在安裝 graphify 前後，快照並 diff 所有它可能動到的治理檔，標出會撞你
# CLAUDE.md router / canon-protection / git hook 的紅旗。
#
# 用法：
#   ./graphify-audit.sh snapshot     # 安裝前：備份現況
#     （然後你手動跑： graphify install --project ）
#   ./graphify-audit.sh diff         # 安裝後：逐項比對、印出改了什麼 + 紅旗
#   ./graphify-audit.sh restore      # 若 diff 不對：把被改的檔還原成安裝前
#   ./graphify-audit.sh reset        # 清掉舊快照，重新來過
#
# 設計原則：本腳本【絕不】自己跑 graphify install。安裝由你手動執行，
# 你才是控制點（minimal blast radius）。在沙盒 repo 用 --project。

set -u

AUDIT_DIR="./.graphify-audit"
BEFORE="$AUDIT_DIR/before"
META="$AUDIT_DIR/meta.txt"

# graphify 可能碰的路徑。相對＝專案層；$HOME 開頭＝user 層（bare install 會寫這裡）。
PROJECT_PATHS=(
  "CLAUDE.md" ".claude" ".cursor/rules" "AGENTS.md"
  ".gitattributes" ".mcp.json" ".graphifyignore" ".git/hooks"
)
USER_PATHS=(
  "$HOME/.claude/settings.json" "$HOME/.claude/settings.local.json"
  "$HOME/.claude/CLAUDE.md" "$HOME/.claude.json" "$HOME/.claude/skills"
)
# 這幾個 settings.json 會額外做「hook 有沒有被覆寫」的結構化檢查
SETTINGS_FILES=(
  ".claude/settings.json" ".claude/settings.local.json"
  "$HOME/.claude/settings.json" "$HOME/.claude/settings.local.json"
)

# ---- 顯示小工具（非 tty 時關掉顏色）----
if [ -t 1 ]; then
  red(){ printf '\033[31m%s\033[0m\n' "$*"; }; grn(){ printf '\033[32m%s\033[0m\n' "$*"; }
  ylw(){ printf '\033[33m%s\033[0m\n' "$*"; }; hdr(){ printf '\n\033[1m== %s ==\033[0m\n' "$*"; }
else
  red(){ echo "$*"; }; grn(){ echo "$*"; }; ylw(){ echo "$*"; }; hdr(){ printf '\n== %s ==\n' "$*"; }
fi

# 把一個路徑映射到 before/ 底下的儲存 key（保留結構、user 與 project 分開）
key_of() {
  local p="$1"
  case "$p" in
    "$HOME"/*) echo "USER/${p#"$HOME"/}";;
    ./*)       echo "PROJECT/${p#./}";;
    *)         echo "PROJECT/$p";;
  esac
}

snap_one() {
  local src="$1"; [ -e "$src" ] || return 0
  local dest="$BEFORE/$(key_of "$src")"
  mkdir -p "$(dirname "$dest")"
  cp -a "$src" "$dest"
}

cmd_snapshot() {
  if [ -d "$BEFORE" ]; then
    red "已存在舊快照：$BEFORE"; echo "先跑 ./graphify-audit.sh reset 再重來。"; exit 1
  fi
  mkdir -p "$BEFORE"
  { echo "snapshot_time=$(date -u +%FT%TZ)"
    echo "cwd=$(pwd)"
    echo "graphify_path=$(command -v graphify || echo '(not found)')"
    echo "graphify_version=$(graphify --version 2>/dev/null || echo '(n/a)')"
    echo "python3=$(command -v python3 || echo '(missing)')"
  } > "$META"
  git config --local --list > "$BEFORE/GIT_CONFIG_LOCAL.txt" 2>/dev/null || true

  local p
  for p in "${PROJECT_PATHS[@]}"; do snap_one "$p"; done
  for p in "${USER_PATHS[@]}";    do snap_one "$p"; done

  grn "快照完成 → $BEFORE"
  cat "$META"
  echo
  ylw "下一步（你手動執行，本腳本不會代跑）："
  echo "    graphify install --project        # 先不要 graphify hook install"
  echo "    ./graphify-audit.sh diff"
}

# 針對單一路徑做 before vs live 的分類與 diff
diff_one() {
  local live="$1"; local b="$BEFORE/$(key_of "$live")"
  local had=0 has=0; [ -e "$b" ] && had=1; [ -e "$live" ] && has=1
  if [ "$had" = 0 ] && [ "$has" = 0 ]; then return 0; fi

  if [ "$had" = 0 ] && [ "$has" = 1 ]; then
    grn "[新增] $live （graphify 建立）"
    [ -f "$live" ] && sed 's/^/    /' "$live" | head -n 40
    return 0
  fi
  if [ "$had" = 1 ] && [ "$has" = 0 ]; then
    red "[刪除] $live —— 安裝前有、現在不見了（異常，請查）"; return 0
  fi

  # 兩邊都在：比對
  if diff -rq "$b" "$live" >/dev/null 2>&1; then
    return 0   # 未變動，不出聲
  fi
  ylw "[變更] $live"
  diff -ruN "$b" "$live" 2>/dev/null | sed 's/^/    /'
}

# CLAUDE.md 專檢：是「附加一段」還是「動了你原本的行」
claude_md_check() {
  local live="$1"; local b="$BEFORE/$(key_of "$live")"
  [ -f "$live" ] || return 0
  if [ ! -f "$b" ]; then ylw "$live 是 graphify 新建的（你原本沒有）"; return 0; fi
  local removed added
  removed=$(diff "$b" "$live" 2>/dev/null | grep -c '^<')
  added=$(diff "$b" "$live" 2>/dev/null | grep -c '^>')
  if [ "$removed" -eq 0 ] && [ "$added" -gt 0 ]; then
    grn "$live：乾淨附加（+$added 行，0 行被動）—— 你的 router 排序未受影響 ✔"
  elif [ "$removed" -eq 0 ] && [ "$added" -eq 0 ]; then
    grn "$live：未變動 ✔"
  else
    red "$live：有 $removed 行被移除/改動（不是純附加）—— router 可能被重排，請逐行看上面 diff"
    ylw "  （少數是尾端換行/空白差異，請自行 eyeball 確認）"
  fi
}

# settings.json 專檢：hook 是 merge 進去、還是覆寫掉你既有的？
settings_hooks_check() {
  local live="$1"; local b="$BEFORE/$(key_of "$live")"
  { [ -f "$live" ] || [ -f "$b" ]; } || return 0
  if ! command -v python3 >/dev/null 2>&1; then
    ylw "$live：無 python3，跳過結構化 hook 檢查（上面的文字 diff 仍有效）"; return 0
  fi
  hdr "settings.json hook 分析：$live"
  python3 - "$b" "$live" <<'PY'
import json, sys
def load(p):
    try:
        with open(p) as f: return json.load(f)
    except Exception: return {}
before, after = load(sys.argv[1]), load(sys.argv[2])

def hooks(cfg):
    # {(event, command): matcher} ；Claude Code schema: hooks[event]=[{matcher, hooks:[{command}]}]
    out={}
    for ev, arr in (cfg.get("hooks") or {}).items():
        for m in (arr or []):
            for h in (m.get("hooks") or []):
                c=h.get("command","")
                out[(ev,c)]=m.get("matcher","")
    return out

hb, ha = hooks(before), hooks(after)
added   = [k for k in ha if k not in hb]
removed = [k for k in hb if k not in ha]

if removed:
    print("  \033[31m紅旗：以下既有 hook 在安裝後消失了（被覆寫？）——若含你的 canon/SHA256 守衛，務必還原：\033[0m")
    for ev,c in removed: print(f"    - [{ev}] {c[:120]}")
else:
    print("  \033[32m✔ 你原本的 hook 全數保留（沒有被覆寫）\033[0m")

if added:
    print("  graphify 新增的 hook：")
    for ev,c in added: print(f"    + [{ev}] {c[:120]}")

# 順帶看看 top-level key 有沒有被動
bk,ak=set(before),set(after)
if ak-bk: print("  新增的 top-level 設定鍵：", ", ".join(sorted(ak-bk)))
if bk-ak: print("  \033[31m消失的 top-level 設定鍵：\033[0m", ", ".join(sorted(bk-ak)))
PY
}

# git hook 專檢：post-commit / pre-commit 有沒有被覆寫
git_hook_check() {
  local h b
  for h in post-commit pre-commit; do
    b="$BEFORE/PROJECT/.git/hooks/$h"; local live=".git/hooks/$h"
    if [ -f "$b" ] && [ -f "$live" ] && ! diff -q "$b" "$live" >/dev/null 2>&1; then
      red "紅旗：.git/hooks/$h 安裝前已存在且被改動 —— 你原本的 $h（build/deploy/canon 刷新）可能被覆寫，未串接。"
    elif [ ! -f "$b" ] && [ -f "$live" ]; then
      grn "✔ .git/hooks/$h 為 graphify 新建（你原本沒有，無覆寫風險）"
    fi
  done
}

cmd_diff() {
  [ -d "$BEFORE" ] || { red "找不到快照。先跑 ./graphify-audit.sh snapshot"; exit 1; }
  hdr "meta"; cat "$META"

  hdr "逐檔 diff（只列有變動/新增/刪除者）"
  local p
  for p in "${PROJECT_PATHS[@]}"; do diff_one "$p"; done
  for p in "${USER_PATHS[@]}";    do diff_one "$p"; done

  hdr "CLAUDE.md：附加 vs 重排"
  claude_md_check "CLAUDE.md"
  claude_md_check "$HOME/.claude/CLAUDE.md"

  local s
  for s in "${SETTINGS_FILES[@]}"; do settings_hooks_check "$s"; done

  hdr "git hook 覆寫檢查"
  git_hook_check
  if [ -f "$BEFORE/GIT_CONFIG_LOCAL.txt" ]; then
    local now; now="$(git config --local --list 2>/dev/null)"
    if ! diff -q "$BEFORE/GIT_CONFIG_LOCAL.txt" <(printf '%s\n' "$now") >/dev/null 2>&1; then
      ylw ".git/config（local）有變動（多半是 graph.json 的 merge driver 註冊）："
      diff -u "$BEFORE/GIT_CONFIG_LOCAL.txt" <(printf '%s\n' "$now") 2>/dev/null | sed 's/^/    /'
    fi
  fi

  hdr "判讀"
  echo "上面出現任何【紅字】= 需人工複核；尤其：settings.json 有 hook 消失、CLAUDE.md 有行被移除、post-commit 被改動。"
  echo "若都是綠色/黃色附加類 → 大致安全，可繼續。"
  echo "不對就跑： ./graphify-audit.sh restore （並執行 graphify claude uninstall 做乾淨移除）"
}

cmd_restore() {
  [ -d "$BEFORE" ] || { red "找不到快照。"; exit 1; }
  ylw "將把下列被改動的檔還原成安裝前狀態（不會刪除 graphify 新建的獨立檔）："
  # PROJECT
  ( cd "$BEFORE/PROJECT" 2>/dev/null && find . -type f -print ) | while read -r rel; do
    rel="${rel#./}"; echo "  ./$rel"; mkdir -p "$(dirname "./$rel")"; cp -a "$BEFORE/PROJECT/$rel" "./$rel"
  done
  # USER
  ( cd "$BEFORE/USER" 2>/dev/null && find . -type f -print ) | while read -r rel; do
    rel="${rel#./}"; echo "  $HOME/$rel"; mkdir -p "$(dirname "$HOME/$rel")"; cp -a "$BEFORE/USER/$rel" "$HOME/$rel"
  done
  grn "已還原被改動的檔。"
  ylw "注意：restore 只回滾『被編輯的檔』。要完全移除 graphify 新增物，另外執行："
  echo "    graphify claude uninstall      # 移除 skill / hook 註冊"
  echo "    rm -rf ./graphify-out ./.claude/skills/graphify"
}

cmd_reset() { rm -rf "$AUDIT_DIR"; grn "已清除 $AUDIT_DIR"; }

case "${1:-}" in
  snapshot) cmd_snapshot;;
  diff)     cmd_diff;;
  restore)  cmd_restore;;
  reset)    cmd_reset;;
  *) echo "用法： $0 {snapshot|diff|restore|reset}"; exit 1;;
esac
