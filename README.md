# 远程解锁 · remote-unlock

人不在电脑前，用手机（或另一台电脑）把 Mac 的锁屏解开。

```
手机/另一台机器  ──SSH──▶  touch ~/.config/remote-unlock/trigger
                                    │
                          launchd（WatchPaths）
                                    │
                     ~/Library/Application Support/RemoteUnlock/remote-unlock
                                    │
                    从钥匙串取密码 ──▶ 模拟键盘输入 ──▶ 屏幕解开
```

为什么需要它：Mac 锁屏之后 SSH 还能连、命令还能跑，但有些事非得解锁屏幕才能干。这套东西就干这一件事，干完就退，不常驻。

## 两个版本，按需选

| 目录 | 是什么 | 适合谁 |
|---|---|---|
| `app/` | **图形版**：六屏向导（体检 → 安装 → 存密码 → 授权 → 自测 → 控制台），打包成 DMG | 不想碰终端的人；给第二台、第三台 Mac 装的时候 |
| `老版本/` | **命令行版**：一个 `.m` 源码 + 安装脚本，编译成一个后台二进制，靠 `touch` 触发 | 想要最小依赖、看得懂全部代码的人 |

图形版**不是**常驻程序——它只负责装和修，真正的解锁仍然由 launchd 后台的二进制完成。两套共用同一个钥匙串条目 `remote-unlock` 和同一个触发文件。

## 安全说明（请先读完再用）

这个工具会把你的登录密码**打进去**，所以边界必须说清楚：

- 密码存在 **macOS 钥匙串**（条目 `remote-unlock`），不写文件、不进日志、不出本机。
- 读取密码走系统自带的 `/usr/bin/security` 中转，不是自己直接开钥匙串——原因见 `app/README.md`（钥匙串的访问控制记在"谁写的"名下，自己写会让后台读取被弹窗拦住）。
- **核心工具没有任何网络行为**：不连服务器、不上报、不遥测。远程触发是你自己搭的 SSH / VPN / 快捷指令，跟这个仓库无关。（`外网触发/` 是**可选附加件**，唯一会联网的部分，默认不装，见文末。）
- 后台进程只做三件事：判断屏幕锁没锁、从钥匙串取密码、模拟键盘。没有别的。
- 触发文件在 `~/.config/remote-unlock/trigger`，任何能在你账户下写文件的程序都能触发一次解锁尝试。**能远程登录你账户的人本来就能做更多事**，这条不是新增的攻击面，但你应该知道。

## 已知限制（写清楚，免得你以为是 bug）

- **冷开机停在登录窗时救不了**：那时用户 session 还没建起来，launchd 的 user agent 也不会跑。这是 macOS 的边界，不是实现问题。
- **密码错了会锁账户**：连续输错会触发系统账户锁定，所以二进制自己限制「最多试 2 次」就放弃。
- **改了二进制就得重新授权**：辅助功能授权绑「路径 + 代码签名指纹」，重编译 = 新指纹 = 要重新勾选一次，没有 API 能代劳。所以二进制固定装在 `~/Library/Application Support/RemoteUnlock/`。
- **launchd 的 WatchPaths 有节流**：约 10 秒内的重复触发会被合并，别指望秒级响应。

## 快速开始

图形版：

```bash
cd app
./build.sh                 # 出 .app 和 DMG（需要 Xcode Command Line Tools）
```

命令行版：

```bash
cd 老版本
bash install-unlock.sh     # 编译 + 装 LaunchAgent + 引导存密码和授权
touch ~/.config/remote-unlock/trigger    # 试一次
tail -5 ~/.config/remote-unlock/agent.log
```

远程触发就是把这行 `touch` 通过 SSH 跑一遍：

```bash
ssh <user>@<your-mac> "touch ~/.config/remote-unlock/trigger"
```

## 环境要求

- macOS 11 及以上（`launchctl bootstrap` 是 Big Sur 起的新 API）
- Xcode Command Line Tools（只要 `clang`，不需要 Xcode 本体，也不需要 Swift）

## 目录

| 路径 | 内容 |
|---|---|
| `app/` | 图形安装器源码：`main.m`（全部界面与安装逻辑）、`build.sh`、`tools/`（画图标、列窗口） |
| `老版本/` | 命令行版源码与脚本，含完整的原理说明和故障排查 |
| `release/` | 打包产物 `远程解锁-1.0.dmg` |
| `外网触发/` | **可选附加件**：没有 SSH/VPN 时，用私有 gist 轮询触发；默认不装 |

## 可选：人在外网、又没有 SSH 时

`外网触发/` 是一个**默认不装**的附加件：本机每 5 秒读一次私有 gist，内容变成 `unlock:<新数字>` 就触发一次解锁。适合"手机没 SSH、没配 VPN、也不在同一网络"的场景。

代价是它是**唯一会联网的部分**（需要把 token 存进钥匙串）。不用它就完全不用管这个目录——核心工具照旧靠 `touch` 触发。

原理、安装、限制、实测记录见 [`外网触发/README.md`](外网触发/README.md)。

## 许可证

MIT，见 [LICENSE](LICENSE)。
