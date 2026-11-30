#!/bin/bash
# remote-unlock 外网触发 · 轮询器
#
# 每 8 秒读一次 secret gist 的内容（一个文件 unlock-cmd.txt）：
#   - 内容变了、且以 unlock: 开头 → touch 一次 trigger，后台解锁任务随即启动
#   - 其它内容 → 只记日志，不触发
#
# 由 launchd（com.local.remote-unlock.poll，StartInterval 5）调起，跑完就退出，不常驻。
# 为什么不用 gist 的 raw 地址：raw 走 CDN，cache-control: max-age=300，改完要等 5 分钟；
# API 是实时的，代价是需要 token（存在钥匙串里，条目 remote-unlock-github）。

set -u

CONF_DIR="$HOME/.config/remote-unlock"
CONF="$CONF_DIR/poll.conf"
STATE="$CONF_DIR/poll-state"
LOG="$CONF_DIR/poll.log"
TRIGGER="$CONF_DIR/trigger"
LOCK="$CONF_DIR/poll.lock"
TOKEN_SERVICE="remote-unlock-github"

log() { printf '%s %s\n' "$(/bin/date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG"; }

# 日志别无限长：超过 200KB 只留最后 500 行
if [ -f "$LOG" ] && [ "$(/usr/bin/stat -f%z "$LOG" 2>/dev/null || echo 0)" -gt 200000 ]; then
  /usr/bin/tail -n 500 "$LOG" > "$LOG.tmp" 2>/dev/null && /bin/mv "$LOG.tmp" "$LOG"
fi

if [ ! -f "$CONF" ]; then log "✗ 缺少 ${CONF}（先跑 install.sh）"; exit 1; fi
# shellcheck disable=SC1090
. "$CONF"
if [ -z "${GIST_ID:-}" ]; then log "✗ poll.conf 里没有 GIST_ID"; exit 1; fi

# 防重入：上一轮还没跑完就跳过（锁超过 1 分钟视为陈旧）
if ! /bin/mkdir "$LOCK" 2>/dev/null; then
  if [ -n "$(/usr/bin/find "$LOCK" -maxdepth 0 -mmin +1 2>/dev/null)" ]; then
    /bin/rmdir "$LOCK" 2>/dev/null
  fi
  exit 0
fi
trap '/bin/rmdir "$LOCK" 2>/dev/null' EXIT

TOKEN=$(/usr/bin/security find-generic-password -s "$TOKEN_SERVICE" -a "$USER" -w 2>/dev/null)
if [ -z "${TOKEN:-}" ]; then log "✗ 钥匙串里没有 ${TOKEN_SERVICE}（先跑 install.sh）"; exit 1; fi

ERRL=$(/usr/bin/mktemp /tmp/ru-poll.XXXXXX)
PROXYARG=""
[ -n "${PROXY:-}" ] && PROXYARG="-x $PROXY"
BODY=$(/usr/bin/curl -sS -m 8 --retry 1 --retry-delay 1 $PROXYARG \
  -H "Authorization: token $TOKEN" \
  -H "Accept: application/vnd.github+json" \
  -H "User-Agent: remote-unlock-poller" \
  "https://api.github.com/gists/$GIST_ID" 2>"$ERRL")
CURLRC=$?

if [ "$CURLRC" -ne 0 ] || [ -z "$BODY" ]; then
  log "⚠️ 网络失败（curl rc=$CURLRC）：$(/usr/bin/head -1 "$ERRL" 2>/dev/null)"
  /bin/rm -f "$ERRL"
  exit 0
fi
/bin/rm -f "$ERRL"

case "$BODY" in
  *'"message"'*)
    ERR=$(printf '%s' "$BODY" | /usr/bin/sed -n 's/.*"message": *"\([^"]*\)".*/\1/p' | /usr/bin/head -1)
    # 同一个错误只记一次，别每 5 秒刷屏
    if [ "$ERR" != "$(cat "$STATE.err" 2>/dev/null)" ]; then
      log "✗ GitHub 返回：$ERR"
      printf '%s' "$ERR" > "$STATE.err"
    fi
    exit 0
    ;;
esac
/bin/rm -f "$STATE.err"

CMD=$(printf '%s' "$BODY" | /usr/bin/plutil -extract 'files.unlock-cmd\.txt.content' raw -o - - 2>/dev/null)
if [ -z "${CMD:-}" ]; then log "✗ 读不出 gist 里的 unlock-cmd.txt"; exit 0; fi
CMD=$(printf '%s' "$CMD" | /usr/bin/tr -d '\r\n')

LAST=$(cat "$STATE" 2>/dev/null || true)
[ "$CMD" = "$LAST" ] && exit 0

case "$CMD" in
  unlock:*)
    if /usr/bin/touch "$TRIGGER" 2>/dev/null; then
      printf '%s' "$CMD" > "$STATE"
      log "ℹ 收到指令「${CMD}」，已触发解锁"
    else
      log "✗ 触发失败：写不了 ${TRIGGER}（下一轮重试）"
    fi
    ;;
  *)
    printf '%s' "$CMD" > "$STATE"
    log "ℹ 指令变成「${CMD}」，不是 unlock: 开头，忽略"
    ;;
esac
exit 0
