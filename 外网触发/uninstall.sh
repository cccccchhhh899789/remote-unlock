#!/bin/bash
# remote-unlock 外网触发 · 卸载器
#
# 默认只停掉轮询、删 plist，钥匙串里的 token 和 poll.conf 都留着（重装不用再贴 token）。
# 带 --purge 才连 token、配置、日志一起删。

set -u

LABEL="com.local.remote-unlock.poll"
CONF_DIR="$HOME/.config/remote-unlock"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
TOKEN_SERVICE="remote-unlock-github"
PURGE=0
[ "${1:-}" = "--purge" ] && PURGE=1

/bin/launchctl bootout "gui/$UID/$LABEL" 2>/dev/null && echo "✓ 已停掉轮询" || echo "（轮询本来就没在跑）"
/bin/rm -f "$PLIST" && echo "✓ 已删 $PLIST"

if [ "$PURGE" = "1" ]; then
  /usr/bin/security delete-generic-password -s "$TOKEN_SERVICE" -a "$USER" >/dev/null 2>&1 \
    && echo "✓ 已删钥匙串里的 token" || echo "（钥匙串里本来就没有）"
  /bin/rm -f "$CONF_DIR/poll.conf" "$CONF_DIR/poll-state" "$CONF_DIR/poll-state.err" "$CONF_DIR/poll.log"
  echo "✓ 已删 poll.conf / 状态 / 日志"
else
  echo "（token、poll.conf、日志都留着；要全删跑：./uninstall.sh --purge）"
fi
