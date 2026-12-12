#!/bin/bash
# 每天自动更新这台 Mac 的工具链：
#   1) Homebrew CLI 工具（brew upgrade --formula）+ 清缓存
#   2) npm 全局包（claude-code / codex / happy-coder… 以及 npm 自身），运行中的单独跳过
#      corepack 不升（跟 brew 的 node 走）；npm 12+ 需 --allow-remote=all 才能拉自己的包
#   3) pip 包（只升同大版本；跨大版本只报告，等人工确认）
#   4) GUI 应用（白名单，升级前先退出；微信 / DeepSeek Harness 在跑就跳过）
#   5) Hermes 本体：用 `hermes update` 自更新（git 安装，不走 brew；brew 的 formula 落后一版）
#
# 绝不自动更新：Clash Party（网络命脉）
# 日志：~/Library/Logs/brew-autoupdate/  保留 3 天
# 输出：只有「有升级」或「有失败」时才打印（Hermes cron 用它决定是否通知）
# 用法：brew-autoupdate.sh [--dry-run]

LOG_DIR="$HOME/Library/Logs/brew-autoupdate"
mkdir -p "$LOG_DIR"
LOG="$LOG_DIR/$(date +%Y%m%d-%H%M).log"
BREW=/opt/homebrew/bin/brew
NPM=/opt/homebrew/bin/npm
PY=/usr/bin/python3
GLOBAL_PY=/usr/local/bin/python3
DIR="$(cd "$(dirname "$0")" && pwd)"
BOUNDED="$DIR/run_bounded.py"

# 固定用 brew 的 node/node-gyp：用户 shell 里 nvm 的 node 可能更旧（npm 12 不认 node <24.15）
export PATH="/opt/homebrew/bin:$PATH"

# GUI 策略：cask|App 名
# 可杀可升（运行中也一样，升级前先杀掉）
CASKS_KILLABLE="openscreen|Openscreen baidunetdisk|BaiduNetdisk_mac tencent-meeting|TencentMeeting videofusion|VideoFusion-macOS intellij-idea|IntelliJ IDEA adrive|aDrive qq|QQ"
# 在跑就跳过（有状态 / 可能在跑长任务）
CASKS_SKIP_IF_RUNNING="wechat|WeChat deepseek-harness|DeepSeek Harness"
# 升完重新打开
REOPEN="QQ"

DRY=0
[ "${1:-}" = "--dry-run" ] && DRY=1

BEFORE=$("$BREW" outdated --formula 2>/dev/null)
NPM_BEFORE=$("$NPM" ls -g --depth=0 2>/dev/null)

# 把 Hermes 网关重启交给 launchd，而不是在本脚本里延迟后台执行。
# 本脚本是 gateway 的 cron 子进程：直接 `hermes gateway restart` 会被
# “有 live cron job” 的保护拒绝（输出还在 /dev/null 里，静默失败）；
# 自己 fork 的后台子进程又可能随 job 结束被一起收走。launchd 作业不在
# gateway 进程树里，30 秒后跑（让本轮飞书通知先发出去）即可。
schedule_hermes_gateway_restart() {
  _why="$1"
  _hlog="$HOME/Library/Logs/brew-autoupdate/hermes-gateway-restart.log"
  _label="com.mint.hermes-gateway-restart.$(date +%s)"
  _bin="${HERMES_BIN:-$HOME/.local/bin/hermes}"
  if launchctl submit -l "$_label" -- /bin/sh -c \
      "sleep 30; '$_bin' gateway restart --yes >>'$_hlog' 2>&1; launchctl remove '$_label'" \
      >/dev/null 2>&1; then
    echo "→ Hermes 网关将由 launchd 在 30 秒后重启（${_why}；日志 ${_hlog}）"
  else
    echo "⚠ launchctl submit 失败，退回到后台子进程重启"
    nohup /bin/sh -c "sleep 30; '$_bin' gateway restart --yes >>'$_hlog' 2>&1" >/dev/null 2>&1 &
  fi
}

{
  echo "=== start $(date '+%F %T')"
  echo "--- brew update"
  "$BREW" update
  echo "--- outdated before:"
  "$BREW" outdated --formula

  if [ $DRY -eq 1 ]; then
    echo "--- dry-run：不执行升级"
    "$GLOBAL_PY" "$DIR/pip_safe_update.py" --dry-run
  else
    echo "--- brew upgrade --formula"
    "$BREW" upgrade --formula
    echo "--- brew cleanup -s"
    "$BREW" cleanup -s

    echo "--- npm update -g（含 npm 自身，逐包排除正在运行的 codex/claude）"
    PKGS=$("$NPM" ls -g --depth=0 --json 2>/dev/null | "$PY" -c 'import json,sys;d=json.load(sys.stdin);print(" ".join(sorted(d.get("dependencies",{}))))')
    BUSY=""
    # corepack 归 brew 的 node 管，不由 npm 自更新
    PKGS=$(echo "$PKGS" | sed 's|npm||; s|corepack||')
    # npm 12 起远程 tarball 默认禁止，自更新要显式放行；旧版 npm 不认这个参数
    ALLOW_REMOTE=""
    NPM_MAJOR=$("$NPM" -v 2>/dev/null | cut -d. -f1)
    if [ "${NPM_MAJOR:-0}" -ge 12 ] 2>/dev/null; then
      ALLOW_REMOTE="--allow-remote=all"
    fi
    # npm 自身真有新版才升（否则 update -g npm 每次都会把 npm 重装一遍）
    NPM_LATEST=$("$NPM" view npm version 2>/dev/null)
    if [ -n "$NPM_LATEST" ] && [ "$NPM_LATEST" != "$("$NPM" -v 2>/dev/null)" ]; then
      echo "npm 自身 $("$NPM" -v) -> $NPM_LATEST，一并升级"
      PKGS="$PKGS npm"
    fi
    if pgrep -f "/opt/homebrew/lib/node_modules/@openai/codex/bin" >/dev/null 2>&1; then
      PKGS=$(echo "$PKGS" | sed 's|@openai/codex||'); BUSY="$BUSY codex"
    fi
    if pgrep -f "/opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/bin" >/dev/null 2>&1; then
      PKGS=$(echo "$PKGS" | sed 's|@anthropic-ai/claude-code||'); BUSY="$BUSY claude"
    fi
    [ -n "$BUSY" ] && echo "SKIP-busy:$BUSY （运行中，本次不动它，其余照常）"
    if [ -n "$(echo "$PKGS" | tr -d ' ')" ]; then
      "$PY" "$BOUNDED" "$NPM" update -g $ALLOW_REMOTE $PKGS
      echo "npm rc=$?"
    else
      echo "SKIP-none: 没有可更新的包"
    fi

    echo "--- pip 安全更新（只升同大版本）"
    PIP_OUT=$("$PY" "$BOUNDED" "$GLOBAL_PY" "$DIR/pip_safe_update.py")
    echo "$PIP_OUT"
    PIP_SUMMARY=$(echo "$PIP_OUT" | grep -E "^⚠️" | head -3)  # 只在失败时提示；升级明细只进日志

    echo "--- 技能更新 / 完整性检查"
    SKILL_OUT=$("$PY" "$DIR/skills_update.py" 2>>"$LOG")
    if [ -n "$SKILL_OUT" ]; then
      echo "$SKILL_OUT" | tee -a "$LOG"
      SKILL_SUMMARY="$SKILL_OUT"
    fi

    echo "--- Hermes 本体自更新（git 安装；拉代码不重启网关，重启在结束前交给 launchd）"
    HERMES_BIN=$(command -v hermes 2>/dev/null || echo "$HOME/.local/bin/hermes")
    H_HOUR=$(date +%H)
    # 「有任务在执行」判断：最近 15 分钟有对话、有未完成的子 agent、有别的定时任务在跑，都算忙。
    # 忙就今天不升，第二天再说——升级要重启网关，正在跑的东西会被打断。
    H_RECENT=$(sqlite3 "$HOME/.hermes/state.db" "select count(*) from messages where timestamp > strftime('%s','now')-900;" 2>/dev/null || echo 0)
    H_DELEG=$(sqlite3 "$HOME/.hermes/state.db" "select count(*) from async_delegations where state not in ('completed','failed','cancelled');" 2>/dev/null || echo 0)
    H_CRON=$(sqlite3 "$HOME/.hermes/cron/executions.db" "select count(*) from executions where status in ('claimed','running') and job_id <> '${HERMES_UPDATE_JOB_ID:-410d6c13d174}';" 2>/dev/null || echo 0)
    if [ "$H_HOUR" -lt 3 ] || [ "$H_HOUR" -gt 6 ]; then
      # 补跑（Mac 睡过头）会在白天触发，此时升级+重启会打断正在用的会话，跳过等第二天
      echo "SKIP-hermes: 当前 ${H_HOUR} 点不在凌晨窗口（03-06），跳过"
    elif [ "${H_RECENT:-0}" -gt 0 ] || [ "${H_DELEG:-0}" -gt 0 ] || [ "${H_CRON:-0}" -gt 0 ]; then
      echo "SKIP-hermes: 有任务在执行（15 分钟内消息 ${H_RECENT:-0} / 未完成子任务 ${H_DELEG:-0} / 其它定时任务 ${H_CRON:-0}），今天跳过"
    else
    H_BEFORE=$("$HERMES_BIN" --version 2>/dev/null | head -1)
    H_CHECK=$("$PY" "$BOUNDED" "$HERMES_BIN" update --check 2>&1)
    echo "$H_CHECK"
    if printf '%s' "$H_CHECK" | grep -qiE "release available|update available"; then
      H_UPD_OUT=$("$PY" "$BOUNDED" "$HERMES_BIN" update --yes --no-gateway-restart 2>&1)
      H_UPD_RC=$?
      echo "$H_UPD_OUT" | tail -15
      H_AFTER=$("$HERMES_BIN" --version 2>/dev/null | head -1)
      if [ -n "$H_AFTER" ] && [ "$H_BEFORE" != "$H_AFTER" ]; then
        echo "HERMES_UPGRADED: ${H_BEFORE} -> ${H_AFTER}"
      else
        echo "HERMES_UPDATE_FAILED: rc=$H_UPD_RC 版本未变（${H_BEFORE}）"
      fi
    else
      echo "SKIP-hermes: 已是最新（${H_BEFORE}）"
    fi
    # 网关进程是否仍在跑更新前的代码：更新成功但重启没落地时，第二天只补重启，
    # 不必等下一次发版（gateway_state.json 的 code_sha 是网关启动时写下的）。
    H_HEAD=$(git -C "$HOME/.hermes/hermes-agent" rev-parse HEAD 2>/dev/null)
    H_GW_SHA=$(/usr/bin/python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("code_sha") or "")' "$HOME/.hermes/gateway_state.json" 2>/dev/null)
    if [ -n "$H_HEAD" ] && [ -n "$H_GW_SHA" ] && [ "$H_HEAD" != "$H_GW_SHA" ]; then
      echo "HERMES_RESTART_NEEDED: 网关仍是 ${H_GW_SHA:0:12}，checkout 是 ${H_HEAD:0:12}"
    fi
    fi

    echo "--- GUI 应用（白名单）"
    CASK_DONE=""
    for entry in $CASKS_KILLABLE; do
      c=${entry%%|*}; app=${entry##*|}
      "$BREW" outdated --cask --quiet 2>/dev/null | grep -qx "$c" || continue
      if pgrep -f "/Applications/$app.app/Contents/MacOS/" >/dev/null 2>&1; then
        echo "cask: $c 在运行，先退出"
        pkill -f "/Applications/$app.app/Contents/MacOS/" 2>/dev/null
        sleep 3
      fi
      "$PY" "$BOUNDED" "$BREW" upgrade --cask --greedy "$c"
      echo "cask $c rc=$?"
      CASK_DONE="$CASK_DONE $c"
      if echo " $REOPEN " | grep -q " $app "; then
        open -a "/Applications/$app.app" 2>/dev/null && echo "reopen $app"
      fi
    done
    for entry in $CASKS_SKIP_IF_RUNNING; do
      c=${entry%%|*}; app=${entry##*|}
      "$BREW" outdated --cask --quiet 2>/dev/null | grep -qx "$c" || continue
      if pgrep -f "/Applications/$app.app/Contents/MacOS/" >/dev/null 2>&1; then
        echo "SKIP-cask:$c （$app 正在运行）"
      else
        "$PY" "$BOUNDED" "$BREW" upgrade --cask --greedy "$c"
        echo "cask $c rc=$?"
        CASK_DONE="$CASK_DONE $c"
      fi
    done
  fi

  echo "--- outdated after:"
  "$BREW" outdated --formula
  echo "=== done $(date '+%F %T')"
} >>"$LOG" 2>&1
RC=$?

AFTER=$("$BREW" outdated --formula 2>/dev/null)
NPM_AFTER=$("$NPM" ls -g --depth=0 2>/dev/null)

# 只保留最近 3 天
find "$LOG_DIR" -name '*.log' -type f -mtime +3 -delete 2>/dev/null

if [ $DRY -eq 1 ]; then
  [ -n "$BEFORE" ] && echo "待更新（dry-run）：$(echo "$BEFORE" | tr '\n' ' ')"
  exit 0
fi

OUT=""
ERRS=$(grep -iE "^Error:|^fatal:|TIMEOUT|Download failed" "$LOG" 2>/dev/null | tail -3 | tr '\n' ' ')
if [ $RC -ne 0 ] || [ -n "$ERRS" ]; then
  OUT="⚠️ 自动更新有失败：${ERRS:-rc=$RC}"
fi

if [ -n "$PIP_SUMMARY" ]; then
  OUT="$OUT
$PIP_SUMMARY"
fi

if [ -n "$SKILL_SUMMARY" ]; then
  OUT="$OUT
$SKILL_SUMMARY"
fi

FAILED_CASKS=$(grep -E "^cask .* rc=[1-9]" "$LOG" 2>/dev/null | sed -E 's/^cask ([^ ]+) rc=.*/\1/' | tr '\n' ' ')
if [ -n "$FAILED_CASKS" ]; then
  OUT="$OUT
⚠️ GUI 升级失败：$FAILED_CASKS"
fi

# Hermes 自更新：成功要让人知道（因为会重启网关），失败必报
HERMES_UP=$(grep -m1 '^HERMES_UPGRADED:' "$LOG" 2>/dev/null | sed 's/^HERMES_UPGRADED: //')
HERMES_RESTART=$(grep -m1 '^HERMES_RESTART_NEEDED:' "$LOG" 2>/dev/null | sed 's/^HERMES_RESTART_NEEDED: //')
if [ -n "$HERMES_UP" ]; then
  OUT="${OUT}${OUT:+
}🔄 Hermes 已自更新：${HERMES_UP}"
elif [ -n "$HERMES_RESTART" ]; then
  OUT="${OUT}${OUT:+
}🔁 Hermes 代码已是最新，但网关还在跑旧版：${HERMES_RESTART}"
fi
if { [ -n "$HERMES_UP" ] || [ -n "$HERMES_RESTART" ]; } && [ "${NO_RESTART:-0}" != "1" ]; then
  schedule_hermes_gateway_restart "${HERMES_UP:-$HERMES_RESTART}"
fi
if grep -q '^HERMES_UPDATE_FAILED' "$LOG" 2>/dev/null; then
  OUT="${OUT}${OUT:+
}⚠️ Hermes 自更新失败，版本没变（见日志）"
fi

if [ -n "$OUT" ]; then
  echo "${OUT#?}"
  echo "日志：$LOG"
fi
# 成功（有升级也算成功）时完全静默，只有失败才推送