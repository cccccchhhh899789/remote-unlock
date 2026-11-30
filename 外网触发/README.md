# 外网触发（可选附加件）

> **状态：可选，默认不装。** 2026-11-30 在本机装过、端到端实测通过，随后按用户要求卸载；代码留档在这里，想用随时可以再装。
>
> 核心工具（`app/`、`老版本/`）**不依赖它，也不需要它**。没有它，用 SSH / VPN / 局域网照样触发。

## 它解决什么问题

正常触发方式是「在你自己的网络里 `touch` 一下触发文件」。可如果你人在外面、手机上没有 SSH、也没配 VPN/Tailscale，就够不着那台 Mac。

这个附加件换了一条路：**把"触发"变成一个你在哪都能改的小文件**，Mac 自己定时去读。

```
手机（浏览器改 gist 内容）
        │
        ▼
  GitHub secret gist（unlock-cmd.txt）
        │  每 5 秒轮询一次 API
        ▼
  poll-unlock.sh ──内容变了且以 unlock: 开头──▶ touch trigger
                                                    │
                                          launchd（WatchPaths）
                                                    │
                                              解锁（原链路）
```

## 为什么不用 gist 的 raw 地址

`gist.githubusercontent.com/.../raw/...` 走 CDN，响应头是 `cache-control: max-age=300`——改完内容最长要等 5 分钟才读得到，实测 5 秒后仍是旧内容。所以必须走 `api.github.com/gists/<id>`（实时），代价是需要一个 token。

## 装

```bash
cd 外网触发
./install.sh <gist-id>        # token 从 $GITHUB_TOKEN 或交互输入
```

`install.sh` 会：

1. 把 token 存进**钥匙串**（条目 `remote-unlock-github`），不写文件；
2. 写 `~/.config/remote-unlock/poll.conf`（只有 gist id，权限 600）；
3. 装 LaunchAgent `com.local.remote-unlock.poll`，每 5 秒跑一次 `poll-unlock.sh`；
4. 立刻自检一轮并打印日志。

> 装之前得先有一个 secret gist，里面放一个文件 `unlock-cmd.txt`，内容随便（比如 `idle`）。

## 用

手机浏览器打开那个 gist → **Edit** → 把 `unlock-cmd.txt` 改成 `unlock:<任意新数字>` → **Update secret gist**。10 秒内屏幕解开。

三条规则：

- 内容必须 `unlock:` 开头，否则只记日志（`idle` = 关）；
- 每次换一个不同的值，内容没变不会重复触发；
- 改完必须点保存。

## 查

```bash
tail -3 ~/.config/remote-unlock/poll.log     # ℹ 收到指令「unlock:…」，已触发解锁
tail -3 ~/.config/remote-unlock/agent.log    # ✓ 解锁成功 / ℹ 屏幕本来就没锁
```

- `⚠️ 网络失败（curl rc=…）`：网络抖动，下一轮自动重试；
- `✗ GitHub 返回：Bad credentials`：token 失效，重跑 `install.sh`。

## 卸

```bash
./uninstall.sh            # 停轮询、删 plist；token 和配置留着，重装不用再贴
./uninstall.sh --purge    # 连钥匙串 token、配置、日志一起删
```

别忘了把 GitHub 上那个 gist 也删掉（网页删，或 `DELETE /gists/<id>`）。

## 限制与风险（用之前先认）

| 情况 | 结果 |
|---|---|
| Mac 睡了 | 轮询停摆，叫不醒 |
| 冷开机停在登录窗 | 救不了（核心工具的已知限制，和这个附加件无关） |
| 断网 / GitHub 不可达 | 不触发，恢复后自动继续 |
| 知道 gist 地址 + 拿到 token | 能触发解锁——secret gist 不可搜索，但地址本身就是凭据 |
| 网络质量差 | 实测 TLS 握手 1.3–5.6 秒，5 秒间隔偶尔会撞锁跳过一轮 |

**这是本仓库唯一会联网的部分。** 核心工具不连任何服务器；用不用这个附加件，自己权衡。

## 实测记录（2026-11-30）

- 装好后 `launchctl print` = `state = running`，`last exit code = 0`，累计 129 轮；
- 改 gist 内容 → 5 秒后 `poll.log` 记「收到指令 unlock:1796042590，已触发解锁」→ `agent.log` 记「屏幕本来就没锁，无需操作」→ trigger mtime 同步更新；
- 期间出现 `curl (35) Recv failure: Connection reset by peer`（TUN/代理链路抖动），下一轮自动恢复；
- 按用户要求卸载：任务、plist、钥匙串条目、配置、日志、gist 全部清理，原解锁链路复查正常。
