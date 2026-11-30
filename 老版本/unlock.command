#!/bin/bash
# unlock.command —— 一键触发解锁（给新会话的 AI / 双击 / SSH 用，无需任何背景知识）
# 原理：touch 触发文件 → launchd 在你的桌面会话里执行 unlock/remote-unlock → 自动输密码解锁。
# 重复执行安全；失败时看末尾提示。
set -uo pipefail

TRIGGER="$HOME/.config/remote-unlock/trigger"
LOG="$HOME/.config/remote-unlock/agent.log"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [ ! -f "$TRIGGER" ]; then
  echo "✗ 触发器还没安装。先执行一次："
  echo "    bash $HERE/install-unlock.sh"
  exit 1
fi

touch "$TRIGGER"
sleep 3

if [ -f "$LOG" ]; then
  echo "── agent.log 最近输出 ──"
  tail -3 "$LOG"
  echo "────────────────────────"
fi

echo "→ 已触发解锁。屏幕亮了就成功；没亮请手动输密码（不要连续重试，错 10 次会锁账户），"
echo "  并把上面 agent.log 的内容发给 AI 排查。"
