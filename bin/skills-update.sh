#!/bin/bash
# 每天检查/更新各类技能，并把「技能消失、读不到、升级失败」报出来。
#
#   builtin  ~/.hermes/hermes-agent/skills    随 hermes 升级；这里只检查是否有新版，不自动升级 Hermes 本体
#   hub      skills.sh / GitHub / ClawHub     hermes skills check → update
#   vendor   厂商 CLI 自带技能                  douyin-open-cli self update
#   local    ~/.hermes/skills                 没有上游，只做完整性检测（消失/不可读）
#
# 输出：有升级或有问题才打印（Hermes cron 用它决定是否通知），其余写日志。
set -uo pipefail

export PATH="$HOME/.local/bin:/opt/homebrew/bin:$PATH"
LOG_DIR="$HOME/.hermes/logs"
LOG="$LOG_DIR/skills-update-$(date +%F).log"
BASELINE="${SKILLS_BASELINE:-$HOME/.config/mac-auto-update/skills-baseline.txt}"
SKILL_ROOT="$HOME/.hermes/skills"
mkdir -p "$LOG_DIR"

OUT=""
note() { echo "$*" >>"$LOG"; }

{
  echo "=== skills check $(date '+%F %T') ==="

  # ---- 1. builtin：只看有没有新版本，不自动升级 Hermes ----
  if command -v hermes >/dev/null 2>&1; then
    if UPD=$(hermes update --check 2>&1); then
      note "hermes update --check: $(echo "$UPD" | tail -3 | tr '\n' ' ')"
      echo "$UPD" | grep -qiE "behind|new commit|update available|可以更新" && echo "BUILTIN-outdated: $(echo "$UPD" | tail -1)"
    else
      echo "BUILTIN-check-failed: $(echo "$UPD" | tail -1)"
    fi
  else
    echo "BUILTIN-check-failed: hermes 命令不可用"
  fi

  # ---- 2. hub 技能 ----
  if command -v hermes >/dev/null 2>&1; then
    HUB_CHECK=$(hermes skills check 2>&1 | tr '\n' ' ')
    case "$HUB_CHECK" in
      *"No hub-installed"*) note "hub: 没有 hub 技能" ;;
      *)
        echo "HUB-update-start"
        if hermes skills update 2>&1 | tail -5 >>"$LOG"; then
          echo "HUB-updated"
        else
          echo "HUB-update-failed: rc=$?"
        fi
        ;;
    esac
  fi

  # ---- 3. 厂商 CLI 自带技能 ----
  for cli in douyin-open-cli; do
    command -v "$cli" >/dev/null 2>&1 || continue
    if "$cli" self update 2>&1 | tail -3 >>"$LOG"; then
      note "$cli self update ok"
    else
      echo "VENDOR-skill-update-failed: $cli rc=$?"
    fi
  done

  # ---- 4. local 技能完整性（基线比对） ----
  CURRENT=$(find "$SKILL_ROOT" -mindepth 2 -maxdepth 4 -name SKILL.md -type f 2>/dev/null \
    | sed "s|^$SKILL_ROOT/||; s|/SKILL.md$||" | sort)
  UNREADABLE=$(find "$SKILL_ROOT" -mindepth 2 -maxdepth 4 -name SKILL.md -type f ! -readable 2>/dev/null \
    | sed "s|^$SKILL_ROOT/||" | tr '\n' ' ')
  [ -n "$UNREADABLE" ] && echo "LOCAL-skill-unreadable: $UNREADABLE"

  if [ -n "$CURRENT" ]; then
    mkdir -p "$(dirname "$BASELINE")"
    if [ -f "$BASELINE" ]; then
      GONE=$(comm -23 "$BASELINE" <(printf '%s\n' "$CURRENT") | tr '\n' ' ')
      ADDED=$(comm -13 "$BASELINE" <(printf '%s\n' "$CURRENT") | tr '\n' ' ')
      [ -n "$ADDED" ] && note "新增技能: $ADDED"
      [ -n "$GONE" ] && echo "LOCAL-skill-missing: $GONE"
    fi
    printf '%s\n' "$CURRENT" >"$BASELINE"
  else
    echo "LOCAL-skill-list-failed: $SKILL_ROOT 下没有读到任何 SKILL.md"
  fi

  echo "=== done $(date '+%F %T')"
} >"$LOG" 2>&1

find "$LOG_DIR" -name 'skills-update-*.log' -type f -mtime +7 -delete 2>/dev/null

# 只把需要人看的内容打到 stdout（cron 据此决定是否通知）
BUILTIN_OUT=$(grep -E "^BUILTIN-outdated:|^BUILTIN-check-failed:" "$LOG" | tail -2)
HUB_OUT=$(grep -E "^HUB-update-failed:" "$LOG" | tail -1)
VENDOR_OUT=$(grep -E "^VENDOR-skill-update-failed:" "$LOG" | tail -1)
MISSING_OUT=$(grep -E "^LOCAL-skill-missing:" "$LOG" | tail -1)
UNREAD_OUT=$(grep -E "^LOCAL-skill-unreadable:" "$LOG" | tail -1)
LISTFAIL_OUT=$(grep -E "^LOCAL-skill-list-failed:" "$LOG" | tail -1)
HUB_UPDATED=$(grep -c "^HUB-updated" "$LOG" 2>/dev/null || true)

[ -n "$BUILTIN_OUT" ] && OUT="$OUT
⚠️ Hermes 有新版本（技能随它更新，未自动升级）：${BUILTIN_OUT#*: }"
[ "${HUB_UPDATED:-0}" -gt 0 ] && OUT="$OUT
✅ hub 技能已更新"
[ -n "$HUB_OUT" ] && OUT="$OUT
⚠️ hub 技能更新失败：${HUB_OUT#*: }"
[ -n "$VENDOR_OUT" ] && OUT="$OUT
⚠️ 厂商技能更新失败：${VENDOR_OUT#*: }"
[ -n "$MISSING_OUT" ] && OUT="$OUT
⚠️ 技能消失：${MISSING_OUT#*: }"
[ -n "$UNREAD_OUT" ] && OUT="$OUT
⚠️ 技能读不到：${UNREAD_OUT#*: }"
[ -n "$LISTFAIL_OUT" ] && OUT="$OUT
⚠️ 技能扫描失败：${LISTFAIL_OUT#*: }"

if [ -n "$OUT" ]; then
  echo "${OUT#?}"
  echo "日志：$LOG"
  exit 0
fi
exit 0