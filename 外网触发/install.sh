#!/bin/bash
# remote-unlock 外网触发 · 安装器
#
# 用法：
#   ./install.sh <gist-id>                 # token 从 $GITHUB_TOKEN 或交互输入
#   GITHUB_TOKEN=ghp_xxx ./install.sh <gist-id>
#
# 做三件事：把 token 存进钥匙串（remote-unlock-github）、写 ~/.config/remote-unlock/poll.conf、
# 装 LaunchAgent（每 5 秒跑一次 poll-unlock.sh）。装完立刻自检一轮。

set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
LABEL="com.local.remote-unlock.poll"
CONF_DIR="$HOME/.config/remote-unlock"
CONF="$CONF_DIR/poll.conf"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
TOKEN_SERVICE="remote-unlock-github"
GIST_ID="${1:-}"

say() { printf '%s\n' "$*"; }

if [ -z "$GIST_ID" ]; then
  say "✗ 用法：./install.sh <gist-id>"
  say "  gist-id 就是 secret gist 网址最后那串，例如 https://gist.github.com/你/<这一段>"
  exit 1
fi
case "$GIST_ID" in
  *[!0-9a-fA-F]*|"") say "✗ gist-id 看起来不对：$GIST_ID"; exit 1 ;;
esac

TOKEN="${GITHUB_TOKEN:-}"
if [ -z "$TOKEN" ]; then
  say "需要一个有 gist 权限的 token（只存在本机钥匙串，不写文件）。"
  printf '粘贴 token（输入不回显）：'
  stty -echo 2>/dev/null || true
  IFS= read -r TOKEN || true
  stty echo 2>/dev/null || true
  printf '\n'
fi
if [ -z "$TOKEN" ]; then say "✗ 没拿到 token，退出"; exit 1; fi

say "→ 存 token 到钥匙串（${TOKEN_SERVICE}）"
# 走 stdin，不进 argv（ps 看不到）
printf '%s\n%s\n' "$TOKEN" "$TOKEN" | \
  /usr/bin/security add-generic-password -U -a "$USER" -s "$TOKEN_SERVICE" -w >/dev/null
if [ "$(/usr/bin/security find-generic-password -s "$TOKEN_SERVICE" -a "$USER" -w 2>/dev/null | /usr/bin/wc -c | /usr/bin/tr -d ' ')" -lt 8 ]; then
  say "✗ 钥匙串写入后读不回来，停在这里"; exit 1
fi
say "  ✓ 已存（长度 $(/usr/bin/security find-generic-password -s "$TOKEN_SERVICE" -a "$USER" -w | /usr/bin/wc -c | /usr/bin/tr -d ' ') 字节）"

say "→ 写 $CONF"
/bin/mkdir -p "$CONF_DIR"
/bin/chmod 700 "$CONF_DIR" 2>/dev/null || true
umask 077
printf 'GIST_ID=%s\n' "$GIST_ID" > "$CONF"
/bin/chmod 600 "$CONF"

say "→ 装 LaunchAgent（每 8 秒轮询一次）"
/bin/mkdir -p "$HOME/Library/LaunchAgents"
/bin/cat > "$PLIST" <<PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>$HERE/poll-unlock.sh</string>
    </array>
    <key>StartInterval</key>
    <integer>8</integer>
    <key>RunAtLoad</key>
    <true/>
    <key>ProcessType</key>
    <string>Background</string>
    <key>LowPriorityIO</key>
    <true/>
</dict>
</plist>
PLIST_EOF
/usr/bin/plutil -lint "$PLIST" >/dev/null

/bin/chmod +x "$HERE/poll-unlock.sh" 2>/dev/null || true
/usr/bin/xattr -d com.apple.quarantine "$HERE/poll-unlock.sh" 2>/dev/null || true

/bin/launchctl bootout "gui/$UID/$LABEL" 2>/dev/null || true
/bin/launchctl bootstrap "gui/$UID" "$PLIST"
/bin/launchctl print "gui/$UID/$LABEL" >/dev/null && say "  ✓ 已加载"

say "→ 自检一轮（等 7 秒）"
/bin/sleep 7
say "---- $CONF_DIR/poll.log 末尾 ----"
/usr/bin/tail -n 5 "$CONF_DIR/poll.log" 2>/dev/null || say "（还没有日志）"
say ""
say "装好了。手机上把 gist 里的 unlock-cmd.txt 改成 unlock:<任意新数字> 并保存，10 秒内屏幕就会解锁。"
say "卸载：./uninstall.sh"
