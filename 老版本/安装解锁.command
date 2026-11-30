#!/bin/bash
# 双击本文件即可安装远程解锁工具。
# 会自动：编译二进制、生成配置、加载后台触发器、引导存密码和授权。
HERE="$(cd "$(dirname "$0")" && pwd)"
bash "$HERE/install-unlock.sh"
echo ""
echo "按回车键关闭本窗口..."
read -r
