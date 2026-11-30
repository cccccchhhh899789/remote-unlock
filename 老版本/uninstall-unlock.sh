#!/bin/bash
# ============================================================
#  远程解锁工具 —— 一键卸载
#
#  会清理：launchd 触发器、LaunchAgents plist、触发文件、日志、钥匙串条目。
#  不会删：unlock 文件夹本身（含源码、二进制、说明），方便你以后重装或带走。
# ============================================================
set -uo pipefail

LABEL="com.local.remote-unlock"
UID_NOW="$(id -u)"
AGENT_PLIST="$HOME/Library/LaunchAgents/com.local.remote-unlock.plist"
TRIGGER_DIR="$HOME/.config/remote-unlock"

echo "======================================================"
echo "  远程解锁工具 · 卸载"
echo "======================================================"

# --- 1. 停掉 launchd 触发器 ---
echo "→ [1/4] 停止后台触发器"
launchctl bootout "gui/$UID_NOW/$LABEL" 2>/dev/null \
    && echo "    ✓ 触发器已停止" \
    || echo "    （触发器本来就没在运行）"

# --- 2. 删 plist ---
echo "→ [2/4] 删除启动配置"
if [ -f "$AGENT_PLIST" ]; then
    rm -f "$AGENT_PLIST" && echo "    ✓ 已删除 plist"
else
    echo "    （无 plist，跳过）"
fi

# --- 3. 删触发文件与日志 ---
echo "→ [3/4] 删除触发文件与日志"
if [ -d "$TRIGGER_DIR" ]; then
    rm -rf "$TRIGGER_DIR" && echo "    ✓ 已删除 $TRIGGER_DIR"
else
    echo "    （无触发目录，跳过）"
fi

# --- 4. 删钥匙串条目 ---
echo "→ [4/4] 删除钥匙串里的登录密码"
if security delete-generic-password -a "$(whoami)" -s remote-unlock >/dev/null 2>&1; then
    echo "    ✓ 已删除钥匙串条目"
else
    echo "    （钥匙串里没有该条目，跳过）"
fi

echo ""
echo "======================================================"
echo "  卸载完成。"
echo "  unlock 文件夹保留未删（含源码/二进制/说明），"
echo "  可随时双击「安装解锁.command」重新安装。"
echo "======================================================"
