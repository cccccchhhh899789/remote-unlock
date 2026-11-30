# 老版本（命令行版，11-14 那套）

**已停用**，2026-11-30 起本机由 `../app/`（图形版安装器）接管。这个文件夹保留的原因只有一个：**换一台 Mac 想用命令行版时，这里的脚本还能直接用**（它们都是 `$HERE` 相对路径，整个文件夹拷走就能跑）。

## 原理

```
另一台设备                     这台 Mac
──────────                     ─────────────────────────────────────────
ssh 用户@IP "touch            ① ~/.config/remote-unlock/trigger（文件被写入）
  ~/.config/remote-unlock/         │
  trigger"                         │ launchd WatchPaths 监听到变化
                                   ▼
                             ② com.local.remote-unlock（LaunchAgent）
                                   │ 启动 unlock/remote-unlock
                                   ▼
                             ③ 读钥匙串 服务名 remote-unlock
                                   │ （经 /usr/bin/security 中转）
                                   ▼
                             ④ 唤醒显示器 → 等屏幕醒
                                   │
                                   ▼
                             ⑤ 模拟键盘：Shift → 逐字符输入密码 → 回车
                                   │（最多试 2 次，防错密码锁账户）
                                   ▼
                             ⑥ 写结果到 agent.log
```

关键点：**解锁由 launchd 起的进程做，不是由 App 或 SSH 会话做**——GUI 会话没起来时 SSH 会话里的进程注入不进登录窗。所以「触发」永远是「碰一下文件，让 launchd 去干活」。

## 判断屏幕是不是锁着

优先级从高到低（沙箱里读 launchd 相关状态一律不可信，会假阴性）：

1. `ioreg -l | grep CGSSessionScreenIsLocked` —— 锁着时命中 2 行
2. `agent.log` 尾行是 `✓ 解锁成功` —— 说明刚解开
3. `screencapture -x` —— 能截到图且不是登录窗
4. `launchctl managername` 输出 `Aqua` —— 有图形会话

## 文件

| 文件 | 是什么 |
|---|---|
| `remote-unlock.m` | 源码（v4.1，带 `--version` / `--check` / `--check-ax` / `--request-access` 开关） |
| `install-unlock.sh` | 装：现场按架构编译 → 生成 plist → `bootout`/`bootstrap` → 引导存密码和授权 |
| `uninstall-unlock.sh` | 卸：停 job、删 plist、删触发文件和日志（密码单独问） |
| `安装解锁.command` / `卸载解锁.command` | 上面两个脚本的双击包装（Finder 里双击就能跑） |
| `unlock.command` | 一键触发一次解锁（等同 `touch ~/.config/remote-unlock/trigger`，但会等你看到结果） |
| `com.local.remote-unlock.plist` | 当时的 LaunchAgent 配置样本（安装脚本会按当前用户名重新生成，这份只是留档） |

> 编译出来的二进制 `remote-unlock` **没有留**（2026-11-30 按用户要求删除；它的 TCC 授权条目已经用不上了）。要恢复就 `bash install-unlock.sh` 重新编一份。

## 装

```bash
cd 老版本
bash install-unlock.sh
```

它会依次：按架构编译 → 生成 `~/Library/LaunchAgents/com.local.remote-unlock.plist` → `bootout` 旧的、`bootstrap` 新的 → 提示你把密码存进钥匙串（服务名 `remote-unlock`）→ 提示你去「系统设置 → 隐私与安全性 → 辅助功能」勾上刚编译出来的那个二进制。

**两个必知**：
- 授权绑「路径 + 代码签名指纹」。**重新编译一次，指纹就变，必须重新勾一次**。
- 装到一半（还没勾授权）时，远程解锁是**断的**：触发能跑，但注入会被系统丢弃。

## 触发

```bash
touch ~/.config/remote-unlock/trigger
```

手机快捷指令里就是一条 SSH：

```bash
ssh 用户名@这台Mac的IP "touch ~/.config/remote-unlock/trigger"
```

## 自检

```bash
./remote-unlock --version         # 打印 remote-unlock 4.1
./remote-unlock --check           # 不注入：0=全通 / 2=没辅助功能 / 3=钥匙串没条目
./remote-unlock --check-ax        # 只查辅助功能，不读钥匙串
./remote-unlock --request-access  # 弹系统授权提示
```

⚠️ **`--check` 报的 `accessibility=granted` 可能是假的**：从终端/App 里跑时，子进程会继承启动它的那个进程的 TCC 信任。要判真，得让 launchd 跑一次（`touch trigger`）然后看 `~/.config/remote-unlock/agent.log`。

## 故障排查

| 现象 | 先看什么 | 常见原因 |
|---|---|---|
| 触发后毫无反应 | `launchctl print gui/$(id -u)/com.local.remote-unlock` | job 没加载：`bootstrap` 失败 / plist 路径写错 |
| 日志写 `✗ 未获得「辅助功能」授权` | 系统设置 → 辅助功能 | 二进制被重编译/换路径，旧勾选失效 |
| 日志写 `✗ 钥匙串无该条目或访问被拒` | `security find-generic-password -s remote-unlock -w` | 密码没存 / 条目被删 / 钥匙串锁着 |
| 日志写 `ℹ 屏幕本来就没锁` | —— | 正常，触发时屏幕是醒的 |
| 日志写 `✗ 两次注入后屏幕仍锁定` | 密码对不对 | 密码错 / 输入法非英文 / 登录窗停着 |
| 短时间内重复触发只跑一次 | —— | launchd 对 WatchPaths 有约 10 秒节流，属正常 |

## 已知限制

- **冷开机停在登录窗救不了**：那时还没有图形会话，模拟键盘注入不进登录窗。
- **错密码 10 次会锁账户**：工具自己限了「最多试 2 次」，但反复触发仍会累积。
- **路径不能挪**：plist 里写死了二进制绝对路径，挪了要改 plist 并重新 `bootstrap`。
- **重编译 = 重新授权**：见上。
