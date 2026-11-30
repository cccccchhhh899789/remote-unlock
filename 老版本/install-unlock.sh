#!/bin/bash
# ============================================================
#  远程解锁工具 —— 一键安装（可移植版）
#
#  换新电脑后，把这个 unlock 文件夹拷过去，双击「安装解锁.command」
#  即可完成安装。本脚本会：
#    1) 按当前机器架构自动重编译二进制（Intel x86_64 / Apple Silicon arm64）
#    2) 按当前用户名动态生成 plist（不写死路径）
#    3) 用现代 launchctl API（bootstrap）加载，开机自启
#    4) 引导你存密码 + 辅助功能授权
#  重复执行安全（相当于重装）。
# ============================================================
set -euo pipefail

TOOLS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AGENT_DIR="$HOME/Library/LaunchAgents"
AGENT_PLIST="$AGENT_DIR/com.local.remote-unlock.plist"
TRIGGER_DIR="$HOME/.config/remote-unlock"
LABEL="com.local.remote-unlock"
UID_NOW="$(id -u)"
ARCH="$(uname -m)"
BIN="$TOOLS_DIR/remote-unlock"

echo "======================================================"
echo "  远程解锁工具 · 安装"
echo "======================================================"
echo "  目标机器：$(uname -m) 架构，用户 $(whoami)"
echo ""

# --- 1. 按架构重编译（确保换电脑后二进制可用） ---
echo "→ [1/4] 编译二进制（$ARCH）"
case "$ARCH" in
    x86_64|arm64) ;;
    *) echo "✗ 不支持的架构：$ARCH"; exit 1 ;;
esac
clang -fobjc-arc -O2 -framework Foundation -framework ApplicationServices -framework IOKit \
    "$TOOLS_DIR/remote-unlock.m" -o "$BIN" 2>&1 | sed 's/^/    /' || {
    echo "✗ 编译失败（可能缺 Xcode 命令行工具）。请先装：xcode-select --install"
    exit 1
}
echo "    ✓ 编译完成"

# --- 2. 动态生成 plist ---
echo "→ [2/4] 生成启动配置（路径按当前用户）"
mkdir -p "$AGENT_DIR" "$TRIGGER_DIR"
touch "$TRIGGER_DIR/trigger"

cat > "$AGENT_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>$BIN</string>
    </array>
    <key>WatchPaths</key>
    <array>
        <string>$TRIGGER_DIR/trigger</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>StandardOutPath</key>
    <string>$TRIGGER_DIR/agent.log</string>
    <key>StandardErrorPath</key>
    <string>$TRIGGER_DIR/agent.log</string>
</dict>
</plist>
EOF
echo "    ✓ 配置已生成"

# --- 3. 加载 launchd ---
echo "→ [3/4] 加载后台触发器"
launchctl bootout "gui/$UID_NOW/$LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$UID_NOW" "$AGENT_PLIST"
sleep 1
if launchctl print "gui/$UID_NOW/$LABEL" >/dev/null 2>&1; then
    echo "    ✓ 触发器已就位"
else
    echo "✗ launchd 没登记成功，请把上面输出发给我排查"
    exit 1
fi

# --- 4. 引导存密码 + 授权 ---
echo "→ [4/4] 一次性设置"
echo ""
echo "  (A) 存登录密码到钥匙串（以后换密码要重存）："
echo "      请运行下面这行，会提示你输入密码："
echo ""
echo "      security add-generic-password -a $(whoami) -s remote-unlock -w"
echo ""
echo "  (B) 辅助功能授权（让本程序能模拟按键）："
echo "      系统设置 → 隐私与安全性 → 辅助功能 → 点 + 选择"
echo "      $BIN"
echo "      并确保勾选开启。"
echo ""
echo "======================================================"
echo "  安装完成。验证："
echo "    1) 先完成上面 (A) 存密码、(B) 授权"
echo "    2) 双击「锁屏」或命令行 shortcuts run 锁屏 锁屏"
echo "    3) 运行: touch $TRIGGER_DIR/trigger"
echo "    4) 看日志: tail -3 $TRIGGER_DIR/agent.log"
echo "       出现 ✓ 解锁成功 即成功"
echo "======================================================"
