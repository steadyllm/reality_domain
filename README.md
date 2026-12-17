# REALITY Target Scout & Monitor

用 [reality_target_check.sh](./reality_target_check.sh) 检查 Xray / sing-box REALITY 目标的 TLS、证书与首页跳转，测量 TCP 建连和 TLS 握手耗时。配套脚本支持每日巡检和 Telegram 告警。

Check REALITY targets, measure connection times, and monitor selected domains with optional Telegram alerts.

**一键运行最新版**，无需 Git 或 root。默认检查内置域名并开启 `--cn`，不会扫描网段或查询本机公网 IP。

```bash
curl -fsSL https://raw.githubusercontent.com/steadyllm/reality_domain/main/run.sh | bash
```

此命令直接执行 GitHub `main` 分支的 [run.sh](./run.sh)。它会向 GreatFire 查询域名的公开记录，并下载 GFWList 在本地匹配。传入域名时只检查指定域名，请勿传入保密域名。

> [!WARNING]
> **机房端口扫描风险 / Port scanning can trigger abuse reports**
>
> 只有显式传入 `--scan`（`/24`，通常 253 个 IP）或 `--wide`（`/22`，约 1016 个 IP）才会探测网段内的 TCP 443 端口。短时间内向大量地址发起连接可能触发 Abuse 工单、IP 封锁或停机。
>
> 在 Hetzner、Netcup、DigitalOcean、Vultr、AWS 等平台上，请先核对服务条款。例如 [Hetzner 的专用服务器协议](https://www.hetzner.com/legal/dedicated-server/)明确禁止扫描他人的网络或 IP。**同一网段不代表已获授权。** 仅在获得目标网段授权且服务商允许时扫描。降低并发仍有风险。
>
> Both local and piped runs check built-ins by default. Only `--scan` (/24) or `--wide` (/22) enables subnet scanning. Only scan authorized networks where your provider permits it.

## 快速开始 / Quick start

需要 Bash、OpenSSL 1.1.1+、支持 HTTP/2 和 TLS 的 curl、Perl、支持 `-P` 的 xargs 和系统 CA 证书。macOS 如使用 LibreSSL，请参阅[环境准备](./reality_target_check.md#环境准备)。

### 一键运行 / Run from a URL

`run.sh` 每次从 `main` 下载主脚本和 `reality_cn.pl`，用 `sha256sum` 或 OpenSSL 校验 SHA-256。校验失败时停止执行，退出时清理临时文件。若用于自动化，请先在 Bash 中执行 `set -o pipefail`，让启动脚本本身下载失败时也返回非零状态。

**精简版 Debian** 可以直接使用上面的命令。缺少 `JSON::PP` 或 `Time::Local` 时，启动器从 [Perl 官方仓库的固定提交](https://github.com/Perl/perl5/tree/b62845c7186b0b6a8e4e83419e6b5ef64ceef3ed) 下载所需模块，校验后仅供本次运行使用，不安装系统软件。没有 `Digest::SHA` 时只关闭查询缓存，下载校验和 `--cn` 仍然生效。

通过 `bash -s --` 传入额外参数。例如，只查询指定域名的公开记录并输出 JSON：

```bash
curl -fsSL https://raw.githubusercontent.com/steadyllm/reality_domain/main/run.sh | bash -s -- --cn-only --json www.example.org
```

<details>
<summary>固定版本命令（默认关闭第三方查询）</summary>

下面的命令固定到[指定提交](https://github.com/steadyllm/reality_domain/tree/5a3be795b24b7ea624f2a985ab952dabdb16e324)，使用 `sha256sum` 独立校验两个文件。无需 Git 或 root。

```bash
(f=$(mktemp -d) || exit 1; trap 'rm -f "$f/check.sh" "$f/reality_cn.pl"; rmdir "$f"' EXIT; base=https://raw.githubusercontent.com/steadyllm/reality_domain/5a3be795b24b7ea624f2a985ab952dabdb16e324; curl -qfsS "$base/reality_target_check.sh" -o "$f/check.sh" && curl -qfsS "$base/reality_cn.pl" -o "$f/reality_cn.pl" && printf '%s  %s\n' ec1a0241e6272c2bc9e245f691b3f2cac149f592cf91ca7669c8a8d4d5fc05ee "$f/check.sh" a2e9be1f60070f32147003ed3262c3a239051acff91db28f1c9c94b4568ac552 "$f/reality_cn.pl" | sha256sum -c - >&2 && bash "$f/check.sh" --builtin-only)
```

末尾的 `--builtin-only` 可换为 `--cn` 来附加大陆可达性记录，或换为 `--cn-only --json www.example.org` 仅查指定域名的公开记录。升级脚本时需同时更新提交 SHA 和两个文件的校验值。

</details>

### 中国大陆可达性参考 / China evidence

`run.sh` 默认开启，直接运行主脚本或巡检脚本时默认关闭。启用后会向 [GreatFire](https://en.greatfire.org/data) 查询指定域名或内置域名的 HTTPS 首页历史，并下载 [GFWList](https://github.com/gfwlist/gfwlist) 在本地匹配。不会向这两个服务提交网段扫描发现的域名。请勿传入保密域名。

```bash
# 与 reality_cn.pl 放在同一目录下运行
bash reality_target_check.sh --cn www.example.org
bash reality_target_check.sh --cn-only --json www.example.org
bash reality_target_monitor.sh --check --cn www.example.org
```

输出分别列出 DNS 污染、HTTPS 连接重置、疑似 SNI 封锁和名单命中。**名单命中或单次超时不能证明 SNI 封锁**。结果附测量时间，无法确定时显示证据不足。公开记录不改变本地测速排名，也不能代替实际客户端测试。[判定条件与缓存说明](./reality_target_check.md#大陆可达性记录)

### 从本地文件运行 / Run a local copy

```bash
# 等同于 --builtin-only 或 --no-scan / Built-ins only
bash reality_target_check.sh

# 只检查指定域名，最多同时检查两个 / Check supplied domains only
bash reality_target_check.sh --jobs 2 www.example.org www.example.net

# 英文进度写入 stderr，JSON 写入 stdout / English logs and JSON results
bash reality_target_check.sh --en --json

bash reality_target_check.sh --help
```

指定域名、`--builtin-only` 或 `--no-scan` 均优先于扫描选项。`--ip`、`--jobs`、`--json` 等选项本身不会开启扫描。

`--jobs N` 限制同时执行的任务数，取值为 1–64。网段扫描默认并发 16，域名检查默认并发 4，两个阶段都受该上限约束。并发数不能保证每秒请求数。

### 结果与配置 / Results and configuration

- 检查 TLS 1.3、X25519、HTTP/2、证书链与主机名、证书剩余有效期（超过 30 天），以及首页 GET 的首跳。
- 同一域名的三次采样直连相同的 IPv4 地址，忽略 curl 代理环境变量和个人配置，分别取 TCP 建连和 TLS 握手耗时的最小值。
- [使用手册](./reality_target_check.md)包含 JSON 字段说明、网段标记规则及 Xray `realitySettings` 和 sing-box `tls.reality` 配置示例。

### 每日健康巡检 / Daily monitoring

[巡检脚本](./reality_target_monitor.sh)独立运行。先用自己的域名替换示例域名。安装定时任务需要 root 和 cron。

```bash
# 单次检查，无需 root，不读取配置、不推送 / One-off check
bash reality_target_monitor.sh --check www.example.org

# 安装每日 09:00 巡检 / Install the daily cron job
sudo bash reality_target_monitor.sh --install www.example.org

# 在服务器上设置 /etc/reality-monitor.conf 中的 TG_TOKEN 与 TG_CHAT 后测试推送
sudo bash reality_target_monitor.sh --test

# 卸载定时任务 / Remove the cron job
sudo bash reality_target_monitor.sh --uninstall
```

要让每日巡检查询公开记录，请在项目目录运行 `sudo bash reality_target_monitor.sh --install --cn www.example.org`。它会安装辅助脚本并保存 `CN_CHECK=1`。改用 `--install --no-cn` 和同样的域名可关闭。单次 `--check` 不读取配置，需单独指定 `--cn`。

配置文件仅支持 `TARGETS`、`NODE_NAME`、`TG_TOKEN`、`TG_CHAT`、`WARN_DAYS`、`UI_LANG` 和 `CN_CHECK`。每行一个 `KEY="值"`，不执行 Shell 表达式。请保持权限为 `600`，真实凭据只保存在服务器上。Telegram 推送需要 Perl 的 `JSON::PP` 模块。

首页检查使用 GET，接受 2xx 和有效的同站 3xx。检查成功返回 `0`，目标异常或配置错误返回 `1`，通知发送失败返回 `2`。不配置 Telegram 时只记日志，`--test` 则要求两个 Telegram 字段都已配置。

## 开发与检查

在仓库根目录运行 `python3 -B -m unittest discover -s tests -v`。测试通过临时目录模拟网络、Telegram 和 cron，不需要真实密钥或 root 权限。

发布新版主脚本或查询工具时，用 `shasum -a 256 reality_target_check.sh reality_cn.pl` 计算校验值，同步更新 `run.sh` 中对应的 `fetch` 行。管道测试会验证两个文件都与启动脚本匹配。

提交前运行 `.githooks/pre-commit` 检查 Git 暂存区。要在当前仓库自动运行，可在确认没有其他自定义钩子后执行 `git config --local core.hooksPath .githooks`。检查会拦截被忽略的文件和部分常见凭据格式，仍需人工核对提交内容。

## License

MIT License
