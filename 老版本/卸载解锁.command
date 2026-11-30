#!/bin/bash
# 双击本文件即可卸载远程解锁工具。
# 会清理：后台触发器、启动配置、触发文件/日志、钥匙串条目。
# 保留 unlock 文件夹本身，方便重装或带走。
HERE="$(cd "$(dirname "$0")" && pwd)"
bash "$HERE/uninstall-unlock.sh"
echo ""
echo "按回车键关闭本窗口..."
read -r
